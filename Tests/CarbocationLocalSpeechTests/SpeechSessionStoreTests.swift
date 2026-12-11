import AVFoundation
@testable import CarbocationLocalSpeech
import Foundation
import XCTest

final class SpeechSessionStoreTests: XCTestCase {
    private func makeTemporaryRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CarbocationSpeechSessionStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func makeSampleSession(
        id: UUID = UUID(),
        title: String = "Live · Sample",
        isTitleCustomized: Bool = false,
        sourceKind: SpeechSessionSourceKind = .liveSystemAudio,
        status: SpeechSessionStatus = .completed,
        createdAt: Date = Date(),
        text: String = "According to a new report, training would lead to a catastrophic failure.",
        extraTailText: String? = nil,
        speakerIdentityMap: SpeakerIdentityMap = SpeakerIdentityMap(),
        audioFilename: String? = nil
    ) -> SpeechSession {
        let speaker0 = SpeakerID(rawValue: "0")
        let speaker1 = SpeakerID(rawValue: "1")
        var segments = [
            TranscriptSegment(text: text, startTime: 0.0, endTime: 4.5, speaker: speaker0)
        ]
        if let extraTailText {
            segments.append(TranscriptSegment(text: extraTailText, startTime: 5.0, endTime: 10.0, speaker: speaker1))
        }
        let transcript = Transcript(
            segments: segments,
            language: SpeechLanguage(code: "en"),
            duration: segments.last?.endTime,
            backend: SpeechBackendDescriptor(kind: .fluidAudio, displayName: "Cohere Transcribe 2 Nano")
        )
        let diarization = DiarizationResult(
            turns: [
                SpeakerTurn(speaker: speaker0, startTime: 0.0, endTime: 4.5),
                SpeakerTurn(speaker: speaker1, startTime: 5.0, endTime: 10.0)
            ],
            speakers: [
                Speaker(id: speaker0),
                Speaker(id: speaker1)
            ],
            speakerVoiceEmbeddings: [
                SpeakerVoiceEmbedding(speaker: speaker0, vector: [0.25, 0.5, 0.75, 1.0], modelIdentifier: "sortformer-test"),
                SpeakerVoiceEmbedding(speaker: speaker1, vector: [1.0, 0.0, -0.5, 0.25], modelIdentifier: "sortformer-test")
            ],
            duration: 10.0
        )
        let analysis = SpeechAnalysisResult(
            transcript: transcript,
            diarization: diarization,
            speakerAttributedTranscript: transcript,
            diarizationStatus: .completed
        )
        let metadata = SpeechSessionMetadata(
            id: id,
            title: title,
            isTitleCustomized: isTitleCustomized,
            sourceKind: sourceKind,
            sourceDescription: sourceKind.displayName,
            createdAt: createdAt,
            updatedAt: createdAt,
            duration: 10.0,
            status: status,
            transcriptionModelName: "Cohere Transcribe 2 Nano (CoreML)",
            diarizationModelName: "FluidAudio streaming Sortformer",
            audioFilename: audioFilename
        )
        return SpeechSession(
            metadata: metadata,
            payload: SpeechSessionPayload(
                analysisResult: analysis,
                speakerIdentityMap: speakerIdentityMap
            )
        )
    }

    func testSaveLoadRoundTripPreservesAnalysisVoiceEmbeddingsAndSpeakerRenames() async throws {
        let root = try makeTemporaryRoot()
        let store = SpeechSessionStore(root: root)

        var identityMap = SpeakerIdentityMap()
        identityMap.setDisplayName("Colin Jost", for: SpeakerID(rawValue: "0"))
        identityMap.setDisplayName("Michael Che", for: SpeakerID(rawValue: "1"))

        let session = makeSampleSession(
            extraTailText: "Senate Democrats voted to keep Chuck Schumer.",
            speakerIdentityMap: identityMap
        )

        let savedMetadata = try await store.saveSession(session)
        XCTAssertEqual(savedMetadata.id, session.id)
        XCTAssertEqual(savedMetadata.segmentCount, 2)
        XCTAssertGreaterThan(savedMetadata.wordCount, 10)
        XCTAssertEqual(savedMetadata.speakerCount, 2)
        XCTAssertEqual(savedMetadata.speakerDisplayNames, ["Colin Jost", "Michael Che"])
        XCTAssertGreaterThan(savedMetadata.bundleByteSize, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.indexFileURL().path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.metadataFileURL(for: session.id).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.payloadFileURL(for: session.id).path))

        let reloaded = try await store.loadSession(id: session.id)
        XCTAssertEqual(reloaded.payload.speakerIdentityMap, identityMap)
        XCTAssertEqual(reloaded.payload.analysisResult.diarization?.speakerVoiceEmbeddings.count, 2)
        XCTAssertEqual(reloaded.displayTranscript.segments.count, 2)
    }

    func testCustomTitleIsPreservedAcrossSubsequentLiveAutosaves() async throws {
        let root = try makeTemporaryRoot()
        let store = SpeechSessionStore(root: root)
        let sessionID = UUID()

        let initial = makeSampleSession(id: sessionID, status: .recording)
        _ = try await store.saveSession(initial)

        let renamed = try await store.updateMetadata(
            id: sessionID,
            title: "SNL Weekend Update Notes",
            isTitleCustomized: true
        )
        XCTAssertEqual(renamed.title, "SNL Weekend Update Notes")
        XCTAssertTrue(renamed.isTitleCustomized)

        // Subsequent live autosave passes isTitleCustomized == false and must not overwrite user's title.
        let autosaveUpdate = makeSampleSession(
            id: sessionID,
            title: "Live · Auto",
            isTitleCustomized: false,
            status: .completed,
            extraTailText: "Additional spoken words."
        )
        let afterAutosave = try await store.saveSession(autosaveUpdate)
        XCTAssertEqual(afterAutosave.title, "SNL Weekend Update Notes")
        XCTAssertTrue(afterAutosave.isTitleCustomized)
        XCTAssertEqual(afterAutosave.status, .completed)
    }

    func testSpeakerRenameMergeAndDeepTranscriptSearch() async throws {
        let root = try makeTemporaryRoot()
        let store = SpeechSessionStore(root: root)

        let filler = Array(repeating: "background commentary", count: 25).joined(separator: " ")
        let sessionA = makeSampleSession(
            createdAt: Date(timeIntervalSince1970: 1_000),
            text: filler,
            extraTailText: "Secret needle phrase zymurgy at the very end."
        )
        let sessionB = makeSampleSession(
            createdAt: Date(timeIntervalSince1970: 2_000),
            text: "Completely unrelated podcast episode about espresso."
        )
        _ = try await store.saveSession(sessionA)
        _ = try await store.saveSession(sessionB)

        var mergedMap = SpeakerIdentityMap()
        mergedMap.setDisplayName("Host", for: SpeakerID(rawValue: "0"))
        mergedMap.merge(SpeakerID(rawValue: "1"), into: SpeakerID(rawValue: "0"))
        let updatedA = try await store.updateSpeakerIdentityMap(id: sessionA.id, speakerIdentityMap: mergedMap)
        XCTAssertEqual(updatedA.metadata.speakerCount, 1)
        XCTAssertEqual(updatedA.metadata.speakerDisplayNames, ["Host"])

        // Newest-first ordering
        let all = try await store.listSessions()
        XCTAssertEqual(all.map(\.id), [sessionB.id, sessionA.id])

        // Deep search past the 240-char excerpt
        let deepMatches = try await store.listSessions(matching: "zymurgy")
        XCTAssertEqual(deepMatches.map(\.id), [sessionA.id])

        // Speaker display name search
        let speakerMatches = try await store.listSessions(matching: "Host")
        XCTAssertEqual(speakerMatches.map(\.id), [sessionA.id])
    }

    func testIndexRebuildsAutomaticallyWhenMissingOrCorrupt() async throws {
        let root = try makeTemporaryRoot()
        let store = SpeechSessionStore(root: root)
        let session = makeSampleSession()
        _ = try await store.saveSession(session)

        // Corrupt index.json
        try Data("not-valid-json".utf8).write(to: store.indexFileURL(), options: .atomic)
        let rebuiltFromCorrupt = try await store.listSessions()
        XCTAssertEqual(rebuiltFromCorrupt.map(\.id), [session.id])

        // Delete index.json entirely
        try FileManager.default.removeItem(at: store.indexFileURL())
        let rebuiltFromMissing = try await store.listSessions()
        XCTAssertEqual(rebuiltFromMissing.map(\.id), [session.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.indexFileURL().path))
    }

    func testMarkInterruptedRecordingsRecoversOnlyRecordingSessions() async throws {
        let root = try makeTemporaryRoot()
        let store = SpeechSessionStore(root: root)
        let recording = makeSampleSession(status: .recording)
        let completed = makeSampleSession(status: .completed)

        _ = try await store.saveSession(recording)
        _ = try await store.saveSession(completed)

        let recoveredCount = try await store.markInterruptedRecordings()
        XCTAssertEqual(recoveredCount, 1)

        let loadedRecording = try await store.loadSession(id: recording.id)
        let loadedCompleted = try await store.loadSession(id: completed.id)
        XCTAssertEqual(loadedRecording.metadata.status, .interrupted)
        XCTAssertEqual(loadedCompleted.metadata.status, .completed)
    }

    func testM4AAACRecordingAndSessionAudioDeletion() async throws {
        let root = try makeTemporaryRoot()
        let store = SpeechSessionStore(root: root)
        let sessionID = UUID()

        // 16 kHz mono AAC recording into session bundle
        let monoURL = store.audioFileURL(for: sessionID, filename: "audio.m4a")
        let monoRecorder = AudioChunkFileRecorder(configuration: AudioRecordingConfiguration(
            fileURL: monoURL,
            format: .m4aAAC(bitRate: 64_000),
            overwriteExistingFile: true,
            createParentDirectories: true
        ))
        let monoSamples = (0..<16_000).map { index in
            Float(sin(2.0 * Double.pi * 440.0 * Double(index) / 16_000.0) * 0.25)
        }
        try await monoRecorder.record(AudioChunk(
            samples: monoSamples,
            sampleRate: 16_000,
            channelCount: 1,
            startTime: 0,
            duration: 1.0
        ))
        let monoSummary = try await monoRecorder.finish()
        XCTAssertNotNil(monoSummary)
        XCTAssertTrue(FileManager.default.fileExists(atPath: monoURL.path))
        let readableMono = try AVAudioFile(forReading: monoURL)
        XCTAssertGreaterThan(readableMono.length, 0)

        // 48 kHz stereo AAC recording sanity check
        let stereoURL = root.appendingPathComponent("stereo-check.m4a")
        let stereoRecorder = AudioChunkFileRecorder(configuration: AudioRecordingConfiguration(
            fileURL: stereoURL,
            format: .m4aAAC(bitRate: 64_000),
            overwriteExistingFile: true,
            createParentDirectories: true
        ))
        let stereoSamples = (0..<48_000).flatMap { index -> [Float] in
            let sample = Float(sin(2.0 * Double.pi * 440.0 * Double(index) / 48_000.0) * 0.25)
            return [sample, sample]
        }
        try await stereoRecorder.record(AudioChunk(
            samples: stereoSamples,
            sampleRate: 48_000,
            channelCount: 2,
            startTime: 0,
            duration: 1.0
        ))
        let stereoSummary = try await stereoRecorder.finish()
        XCTAssertNotNil(stereoSummary)
        let readableStereo = try AVAudioFile(forReading: stereoURL)
        XCTAssertGreaterThan(readableStereo.length, 0)

        // Save session referencing audio.m4a, verify audioByteSize, then delete audio only.
        let session = makeSampleSession(id: sessionID, audioFilename: "audio.m4a")
        let saved = try await store.saveSession(session)
        let savedAudioBytes = try XCTUnwrap(saved.audioByteSize)
        XCTAssertGreaterThan(savedAudioBytes, 0)
        XCTAssertLessThan(savedAudioBytes, 40_000) // Compressed AAC 1s mono + MP4 container << 64 KB float32 PCM

        let afterAudioDelete = try await store.deleteAudio(for: sessionID)
        XCTAssertNil(afterAudioDelete.audioFilename)
        XCTAssertNil(afterAudioDelete.audioByteSize)
        XCTAssertFalse(FileManager.default.fileExists(atPath: monoURL.path))
        XCTAssertLessThan(afterAudioDelete.bundleByteSize, saved.bundleByteSize)

        // Transcript still intact after deleting audio
        let reloaded = try await store.loadSession(id: sessionID)
        XCTAssertEqual(reloaded.metadata.segmentCount, 1)

        // Delete entire session
        try await store.deleteSession(id: sessionID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.sessionDirectory(for: sessionID).path))
        let remaining = try await store.listSessions()
        XCTAssertTrue(remaining.isEmpty)
    }
}
