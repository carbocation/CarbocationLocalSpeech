import CarbocationLocalSpeech
@testable import CarbocationLocalSpeechRuntime
import XCTest

final class CarbocationLocalSpeechRuntimeTests: XCTestCase {
    func testSelectionParsing() throws {
        let id = UUID()
        XCTAssertEqual(try LocalSpeechEngine.selection(from: id.uuidString), .installed(id))
        XCTAssertEqual(try LocalSpeechEngine.selection(from: "system.apple-speech"), .system(.appleSpeech))
        XCTAssertThrowsError(try LocalSpeechEngine.selection(from: "bad"))
    }

    func testTranscribeRequiresLoadedSelection() async {
        let engine = LocalSpeechEngine()
        do {
            _ = try await engine.transcribe(
                audio: PreparedAudio(samples: [], sampleRate: 16_000),
                options: TranscriptionOptions()
            )
            XCTFail("Expected no loaded selection error.")
        } catch let error as LocalSpeechEngineError {
            XCTAssertEqual(error.errorDescription, LocalSpeechEngineError.noSelectionLoaded.errorDescription)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testAnalyzerASROnlyReturnsNilDiarization() async throws {
        let transcript = Transcript(segments: [
            TranscriptSegment(text: "hello", startTime: 0, endTime: 0.5)
        ])
        let analyzer = LocalSpeechAnalyzer(transcriber: MockSpeechTranscriber(transcript: transcript))

        let result = try await analyzer.analyze(
            audio: PreparedAudio(samples: Array(repeating: 0, count: 1_600), sampleRate: 16_000),
            options: SpeechAnalysisOptions()
        )

        XCTAssertEqual(result.transcript, transcript)
        XCTAssertNil(result.diarization)
        XCTAssertNil(result.speakerAttributedTranscript)
        XCTAssertEqual(result.diarizationStatus, .notRequested)
    }

    func testAnalyzerDiarizationRequestRequiresRegisteredDiarizer() async {
        let analyzer = LocalSpeechAnalyzer(transcriber: MockSpeechTranscriber())

        do {
            _ = try await analyzer.analyze(
                audio: PreparedAudio(samples: [], sampleRate: 16_000),
                options: SpeechAnalysisOptions(diarization: DiarizationRequest())
            )
            XCTFail("Expected unsupported feature error.")
        } catch let error as SpeechAnalysisError {
            XCTAssertEqual(
                error.errorDescription,
                SpeechAnalysisError.unsupportedFeature(
                    "Diarization was requested, but no speaker diarizer is registered."
                ).errorDescription
            )
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testAnalyzerCombinesTranscriptDiarizationAndSpeakerAttribution() async throws {
        let speaker = SpeakerID(rawValue: "A")
        let transcript = Transcript(segments: [
            TranscriptSegment(
                text: "hello",
                startTime: 0,
                endTime: 0.5,
                words: [TranscriptWord(text: "hello", startTime: 0, endTime: 0.5)]
            )
        ])
        let diarization = DiarizationResult(
            turns: [SpeakerTurn(speaker: speaker, startTime: 0, endTime: 0.5, isExclusive: true)],
            exclusiveTurns: [SpeakerTurn(speaker: speaker, startTime: 0, endTime: 0.5, isExclusive: true)],
            speakers: [Speaker(id: speaker)],
            duration: 0.5,
            diagnostics: [SpeechDiagnostic(source: "test", message: "diarized")]
        )
        let analyzer = LocalSpeechAnalyzer(
            transcriber: MockSpeechTranscriber(transcript: transcript),
            diarizer: MockSpeakerDiarizer(result: diarization)
        )

        let result = try await analyzer.analyze(
            audio: PreparedAudio(samples: Array(repeating: 0, count: 8_000), sampleRate: 16_000),
            options: SpeechAnalysisOptions(diarization: DiarizationRequest())
        )

        XCTAssertEqual(result.diarization, diarization)
        XCTAssertEqual(result.diarizationStatus, .completed)
        XCTAssertEqual(result.speakerAttributedTranscript?.segments.first?.speaker, speaker)
        XCTAssertEqual(result.speakerAttributedTranscript?.segments.first?.words.first?.speaker, speaker)
        XCTAssertTrue(result.diagnostics.contains { $0.source == "test" })
        XCTAssertTrue(result.diagnostics.contains { $0.source == "merger" })
    }

    func testAnalyzerFilePathUsesFileBasedDiarizationWithoutPreloadingAudio() async throws {
        let speaker = SpeakerID(rawValue: "speaker_0")
        let transcript = Transcript(segments: [
            TranscriptSegment(text: "file path", startTime: 0, endTime: 0.5)
        ])
        let diarization = DiarizationResult(
            turns: [SpeakerTurn(speaker: speaker, startTime: 0, endTime: 0.5)],
            speakers: [Speaker(id: speaker)],
            duration: 0.5
        )
        let analyzer = LocalSpeechAnalyzer(
            transcriber: FileOnlyTranscriber(transcript: transcript),
            diarizer: FileOnlySpeakerDiarizer(result: diarization)
        )

        let result = try await analyzer.analyze(
            file: URL(fileURLWithPath: "/tmp/nonexistent-\(UUID().uuidString).wav"),
            options: SpeechAnalysisOptions(diarization: DiarizationRequest())
        )

        XCTAssertEqual(result.transcript, transcript)
        XCTAssertEqual(result.diarization, diarization)
        XCTAssertEqual(result.speakerAttributedTranscript?.segments.first?.speaker, speaker)
    }

    func testStreamingAnalyzerDiarizationRequestRequiresRegisteredStreamingDiarizer() async {
        let analyzer = LocalSpeechAnalyzer(transcriber: MockSpeechTranscriber())
        let audio = AsyncThrowingStream<AudioChunk, Error> { continuation in
            continuation.finish()
        }

        do {
            for try await _ in analyzer.stream(
                audio: audio,
                options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest())
            ) {}
            XCTFail("Expected unsupported feature error.")
        } catch let error as SpeechAnalysisError {
            XCTAssertEqual(
                error.errorDescription,
                SpeechAnalysisError.unsupportedFeature(
                    "Streaming diarization was requested, but no streaming speaker diarizer is registered."
                ).errorDescription
            )
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testStreamingAnalyzerFansOutAudioAndEmitsSpeakerAttributedSnapshots() async throws {
        let speaker = SpeakerID(rawValue: "A")
        let transcript = Transcript(segments: [
            TranscriptSegment(
                text: "hello",
                startTime: 0,
                endTime: 0.2,
                words: [TranscriptWord(text: "hello", startTime: 0, endTime: 0.2)]
            )
        ])
        let diarization = DiarizationResult(
            turns: [SpeakerTurn(speaker: speaker, startTime: 0, endTime: 0.2)],
            speakers: [Speaker(id: speaker)],
            duration: 0.2,
            backend: SpeechBackendDescriptor(kind: .mock, displayName: "Mock Streaming Diarizer")
        )
        let asrRecorder = AudioChunkRecorder()
        let diarizationRecorder = AudioChunkRecorder()
        let analyzer = LocalSpeechAnalyzer(
            transcriber: RecordingStreamingTranscriber(
                recorder: asrRecorder,
                events: [
                    .snapshot(StreamingTranscriptSnapshot(stable: transcript)),
                    .completed(transcript)
                ]
            ),
            streamingDiarizer: RecordingStreamingDiarizer(
                recorder: diarizationRecorder,
                snapshots: [StreamingDiarizationSnapshot(stable: diarization)]
            )
        )

        let stream = analyzer.stream(
            audio: testAudioChunks(),
            options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                attributionJitterBufferDelay: 0
            ))
        )

        var events: [StreamingSpeechAnalysisEvent] = []
        for try await event in stream {
            events.append(event)
        }

        let asrChunks = await asrRecorder.recordedChunks()
        let diarizationChunks = await diarizationRecorder.recordedChunks()
        XCTAssertEqual(asrChunks.map(\.startTime), [0, 0.1])
        XCTAssertEqual(diarizationChunks.map(\.startTime), [0, 0.1])

        XCTAssertTrue(events.contains { event in
            if case .diarization(let snapshot) = event {
                return snapshot.stable.turns.first?.speaker == speaker
            }
            return false
        })
        XCTAssertTrue(events.contains { event in
            if case .speakerAttributedSnapshot(let snapshot) = event {
                return snapshot.stable.segments.first?.speaker == speaker
                    && snapshot.stable.segments.first?.words.first?.speaker == speaker
            }
            return false
        })
        XCTAssertTrue(events.contains { event in
            if case .completed(let result) = event {
                return result.diarization == diarization
                    && result.diarizationStatus == .completed
                    && result.speakerAttributedTranscript?.segments.first?.speaker == speaker
            }
            return false
        })
    }

    func testStreamingAnalyzerToleratesDuplicateStableSegmentIDsDuringRestoration() async throws {
        let duplicateID = UUID()
        let transcript = Transcript(segments: [
            TranscriptSegment(
                id: duplicateID,
                text: "first",
                startTime: 0,
                endTime: 0.2,
                words: [TranscriptWord(text: "first", startTime: 0, endTime: 0.2)]
            ),
            TranscriptSegment(
                id: duplicateID,
                text: "second",
                startTime: 0.2,
                endTime: 0.4,
                words: [TranscriptWord(text: "second", startTime: 0.2, endTime: 0.4)]
            )
        ])
        let analyzer = LocalSpeechAnalyzer(
            transcriber: RecordingStreamingTranscriber(
                recorder: AudioChunkRecorder(),
                events: [
                    .snapshot(StreamingTranscriptSnapshot(stable: transcript)),
                    .snapshot(StreamingTranscriptSnapshot(stable: transcript)),
                    .completed(transcript)
                ]
            )
        )

        let stream = analyzer.stream(
            audio: testAudioChunks(),
            options: StreamingSpeechAnalysisOptions()
        )

        var completedResult: SpeechAnalysisResult?
        for try await event in stream {
            if case .completed(let result) = event {
                completedResult = result
            }
        }

        XCTAssertEqual(completedResult?.transcript?.segments.map(\.text), ["first", "second"])
    }

    func testStreamingAnalyzerToleratesDuplicateStableSegmentIDsDuringDiarizationReconciliation() async throws {
        let duplicateID = UUID()
        let speakerA = SpeakerID(rawValue: "A")
        let speakerB = SpeakerID(rawValue: "B")
        let transcript = Transcript(segments: [
            TranscriptSegment(
                id: duplicateID,
                text: "first",
                startTime: 0,
                endTime: 0.2,
                words: [TranscriptWord(text: "first", startTime: 0, endTime: 0.2)]
            ),
            TranscriptSegment(
                id: duplicateID,
                text: "second",
                startTime: 0.2,
                endTime: 0.4,
                words: [TranscriptWord(text: "second", startTime: 0.2, endTime: 0.4)]
            )
        ])
        let diarization = DiarizationResult(
            turns: [
                SpeakerTurn(speaker: speakerA, startTime: 0, endTime: 0.2),
                SpeakerTurn(speaker: speakerB, startTime: 0.2, endTime: 0.4)
            ],
            speakers: [Speaker(id: speakerA), Speaker(id: speakerB)],
            duration: 0.4
        )
        let analyzer = LocalSpeechAnalyzer(
            transcriber: RecordingStreamingTranscriber(
                recorder: AudioChunkRecorder(),
                events: [
                    .snapshot(StreamingTranscriptSnapshot(stable: transcript)),
                    .completed(transcript)
                ]
            ),
            streamingDiarizer: RecordingStreamingDiarizer(
                recorder: AudioChunkRecorder(),
                snapshots: [StreamingDiarizationSnapshot(stable: diarization)]
            )
        )

        let stream = analyzer.stream(
            audio: testAudioChunks(),
            options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                attributionJitterBufferDelay: 0
            ))
        )

        var completedResult: SpeechAnalysisResult?
        for try await event in stream {
            if case .completed(let result) = event {
                completedResult = result
            }
        }

        XCTAssertEqual(completedResult?.transcript?.segments.map(\.text), ["first", "second"])
        XCTAssertEqual(completedResult?.diarizationStatus, .completed)
    }

    func testStreamingAnalyzerReconcilesConfiguredSpeakerIdentityAliases() async throws {
        let canonicalSpeaker = SpeakerID(rawValue: "speaker_0")
        let recoverySpeaker = SpeakerID(rawValue: "recovery_1_speaker_0")
        let transcript = Transcript(segments: [
            TranscriptSegment(
                text: "recovered",
                startTime: 0,
                endTime: 0.2,
                words: [TranscriptWord(text: "recovered", startTime: 0, endTime: 0.2)]
            )
        ])
        let diarization = DiarizationResult(
            turns: [SpeakerTurn(speaker: recoverySpeaker, startTime: 0, endTime: 0.2)],
            speakers: [Speaker(id: recoverySpeaker, displayName: "Speaker 0 (recovery 1)")],
            duration: 0.2,
            backend: SpeechBackendDescriptor(kind: .mock, displayName: "Mock Streaming Diarizer")
        )
        let analyzer = LocalSpeechAnalyzer(
            transcriber: RecordingStreamingTranscriber(
                recorder: AudioChunkRecorder(),
                events: [
                    .snapshot(StreamingTranscriptSnapshot(stable: transcript)),
                    .completed(transcript)
                ]
            ),
            streamingDiarizer: RecordingStreamingDiarizer(
                recorder: AudioChunkRecorder(),
                snapshots: [StreamingDiarizationSnapshot(stable: diarization)]
            )
        )

        let stream = analyzer.stream(
            audio: testAudioChunks(),
            options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                attributionJitterBufferDelay: 0,
                speakerIdentityReconciliation: SpeakerIdentityReconciliationOptions(aliases: [
                    recoverySpeaker.rawValue: canonicalSpeaker.rawValue
                ])
            ))
        )

        var emittedDiarization: StreamingDiarizationSnapshot?
        var completedResult: SpeechAnalysisResult?
        for try await event in stream {
            switch event {
            case .diarization(let snapshot):
                emittedDiarization = snapshot
            case .completed(let result):
                completedResult = result
            case .transcription, .speakerAttributedSnapshot:
                break
            }
        }

        XCTAssertEqual(emittedDiarization?.stable.turns.first?.speaker, canonicalSpeaker)
        XCTAssertEqual(emittedDiarization?.stable.speakers.first?.id, canonicalSpeaker)
        XCTAssertEqual(completedResult?.diarization?.turns.first?.speaker, canonicalSpeaker)
        XCTAssertEqual(completedResult?.speakerAttributedTranscript?.segments.first?.speaker, canonicalSpeaker)
    }

    func testStreamingAnalyzerReconcilesVoiceEmbeddingAliases() async throws {
        let canonicalSpeaker = SpeakerID(rawValue: "speaker_0")
        let recoverySpeaker = SpeakerID(rawValue: "recovery_1_speaker_0")
        let transcript = Transcript(segments: [
            TranscriptSegment(
                text: "one",
                startTime: 0,
                endTime: 0.1,
                words: [TranscriptWord(text: "one", startTime: 0, endTime: 0.1)]
            ),
            TranscriptSegment(
                text: "two",
                startTime: 0.1,
                endTime: 0.2,
                words: [TranscriptWord(text: "two", startTime: 0.1, endTime: 0.2)]
            )
        ])
        let firstSnapshot = StreamingDiarizationSnapshot(stable: DiarizationResult(
            turns: [SpeakerTurn(speaker: canonicalSpeaker, startTime: 0, endTime: 0.1)],
            speakers: [Speaker(id: canonicalSpeaker)],
            speakerVoiceEmbeddings: [
                SpeakerVoiceEmbedding(
                    speaker: canonicalSpeaker,
                    vector: [1, 0],
                    modelIdentifier: "test",
                    speechDuration: 2,
                    sampleCount: 2
                )
            ],
            duration: 0.1
        ))
        let recoverySnapshot = StreamingDiarizationSnapshot(stable: DiarizationResult(
            turns: [SpeakerTurn(speaker: recoverySpeaker, startTime: 0.1, endTime: 0.2)],
            speakers: [Speaker(id: recoverySpeaker)],
            speakerVoiceEmbeddings: [
                SpeakerVoiceEmbedding(
                    speaker: recoverySpeaker,
                    vector: [0.999, 0.01],
                    modelIdentifier: "test",
                    speechDuration: 2,
                    sampleCount: 2
                )
            ],
            duration: 0.2
        ))
        let analyzer = LocalSpeechAnalyzer(
            transcriber: RecordingStreamingTranscriber(
                recorder: AudioChunkRecorder(),
                events: [
                    .snapshot(StreamingTranscriptSnapshot(stable: transcript)),
                    .completed(transcript)
                ]
            ),
            streamingDiarizer: RecordingStreamingDiarizer(
                recorder: AudioChunkRecorder(),
                snapshots: [firstSnapshot, recoverySnapshot]
            )
        )

        let stream = analyzer.stream(
            audio: testAudioChunks(),
            options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                attributionJitterBufferDelay: 0,
                speakerIdentityReconciliation: SpeakerIdentityReconciliationOptions(
                    voiceEmbeddingMatching: SpeakerVoiceEmbeddingMatchingOptions()
                )
            ))
        )

        var completedResult: SpeechAnalysisResult?
        for try await event in stream {
            if case .completed(let result) = event {
                completedResult = result
            }
        }

        XCTAssertEqual(completedResult?.diarization?.turns.map(\.speaker), [canonicalSpeaker, canonicalSpeaker])
        XCTAssertEqual(
            completedResult?.diarization?.speakerVoiceEmbeddings.map(\.speaker),
            [canonicalSpeaker]
        )
        XCTAssertEqual(
            completedResult?.speakerAttributedTranscript?.segments.compactMap(\.speaker),
            [canonicalSpeaker, canonicalSpeaker]
        )
    }

    func testStreamingAnalyzerLocksAttributedStableWindowAcrossDiarizationUpdates() async throws {
        let speakerA = SpeakerID(rawValue: "A")
        let speakerB = SpeakerID(rawValue: "B")
        let transcript = Transcript(segments: [
            TranscriptSegment(
                text: "old",
                startTime: 0,
                endTime: 0.2,
                words: [TranscriptWord(text: "old", startTime: 0, endTime: 0.2)]
            ),
            TranscriptSegment(
                text: "current",
                startTime: 1.0,
                endTime: 1.2,
                words: [TranscriptWord(text: "current", startTime: 1.0, endTime: 1.2)]
            )
        ])
        let fullDiarization = DiarizationResult(
            turns: [
                SpeakerTurn(speaker: speakerA, startTime: 0, endTime: 0.2),
                SpeakerTurn(speaker: speakerB, startTime: 1.0, endTime: 1.2)
            ],
            speakers: [Speaker(id: speakerA), Speaker(id: speakerB)],
            duration: 1.2
        )
        let recentOnlyDiarization = DiarizationResult(
            turns: [SpeakerTurn(speaker: speakerB, startTime: 1.0, endTime: 1.2)],
            speakers: [Speaker(id: speakerB)],
            duration: 1.2
        )
        let analyzer = LocalSpeechAnalyzer(
            transcriber: ChunkedStreamingTranscriber(eventsByChunk: [
                [.snapshot(StreamingTranscriptSnapshot(stable: transcript))],
                [.snapshot(StreamingTranscriptSnapshot(stable: transcript)), .completed(transcript)]
            ]),
            streamingDiarizer: RecordingStreamingDiarizer(
                recorder: AudioChunkRecorder(),
                snapshots: [
                    StreamingDiarizationSnapshot(stable: fullDiarization),
                    StreamingDiarizationSnapshot(stable: recentOnlyDiarization)
                ]
            )
        )

        let stream = analyzer.stream(
            audio: testAudioChunks(startTimes: [0, 1.0]),
            options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                attributionLookbackWindow: 0.5,
                attributionJitterBufferDelay: 0
            ))
        )

        var lastAttributedSnapshot: StreamingTranscriptSnapshot?
        for try await event in stream {
            if case .speakerAttributedSnapshot(let snapshot) = event {
                lastAttributedSnapshot = snapshot
            }
        }

        let attributedSegments = try XCTUnwrap(lastAttributedSnapshot?.stable.segments)
        XCTAssertEqual(attributedSegments.first { $0.text == "old" }?.speaker, speakerA)
        XCTAssertEqual(attributedSegments.first { $0.text == "current" }?.speaker, speakerB)
    }

    func testStreamingAnalyzerReconcilesOnlyChangedLockedSegments() async throws {
        let removedID = UUID()
        let preservedID = UUID()
        let currentID = UUID()
        let speakerA = SpeakerID(rawValue: "A")
        let speakerB = SpeakerID(rawValue: "B")
        let speakerC = SpeakerID(rawValue: "C")
        let removed = TranscriptSegment(
            id: removedID,
            text: "removed",
            startTime: 0,
            endTime: 0.2,
            words: [TranscriptWord(text: "removed", startTime: 0, endTime: 0.2)]
        )
        let preserved = TranscriptSegment(
            id: preservedID,
            text: "preserved",
            startTime: 0.3,
            endTime: 0.5,
            words: [TranscriptWord(text: "preserved", startTime: 0.3, endTime: 0.5)]
        )
        let current = TranscriptSegment(
            id: currentID,
            text: "current",
            startTime: 1.0,
            endTime: 1.2,
            words: [TranscriptWord(text: "current", startTime: 1.0, endTime: 1.2)]
        )
        let firstTranscript = Transcript(segments: [removed, preserved, current])
        let revisedTranscript = Transcript(segments: [preserved, current])
        let fullDiarization = DiarizationResult(
            turns: [
                SpeakerTurn(speaker: speakerA, startTime: 0, endTime: 0.2),
                SpeakerTurn(speaker: speakerB, startTime: 0.3, endTime: 0.5),
                SpeakerTurn(speaker: speakerC, startTime: 1.0, endTime: 1.2)
            ],
            speakers: [Speaker(id: speakerA), Speaker(id: speakerB), Speaker(id: speakerC)],
            duration: 1.2
        )
        let recentOnlyDiarization = DiarizationResult(
            turns: [SpeakerTurn(speaker: speakerC, startTime: 1.0, endTime: 1.2)],
            speakers: [Speaker(id: speakerC)],
            duration: 1.2
        )
        let analyzer = LocalSpeechAnalyzer(
            transcriber: ChunkedStreamingTranscriber(eventsByChunk: [
                [.snapshot(StreamingTranscriptSnapshot(stable: firstTranscript))],
                [.snapshot(StreamingTranscriptSnapshot(stable: revisedTranscript)), .completed(revisedTranscript)]
            ]),
            streamingDiarizer: RecordingStreamingDiarizer(
                recorder: AudioChunkRecorder(),
                snapshots: [
                    StreamingDiarizationSnapshot(stable: fullDiarization),
                    StreamingDiarizationSnapshot(stable: recentOnlyDiarization)
                ]
            )
        )

        let stream = analyzer.stream(
            audio: testAudioChunks(startTimes: [0, 1.0]),
            options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                attributionLookbackWindow: 0.5,
                attributionJitterBufferDelay: 0
            ))
        )

        var lastAttributedSnapshot: StreamingTranscriptSnapshot?
        for try await event in stream {
            if case .speakerAttributedSnapshot(let snapshot) = event {
                lastAttributedSnapshot = snapshot
            }
        }

        let attributedSegments = try XCTUnwrap(lastAttributedSnapshot?.stable.segments)
        XCTAssertNil(attributedSegments.first { $0.text == "removed" })
        XCTAssertEqual(attributedSegments.first { $0.text == "preserved" }?.speaker, speakerB)
        XCTAssertEqual(attributedSegments.first { $0.text == "current" }?.speaker, speakerC)
    }

    func testStreamingAnalyzerPrunesLockedAttributionCacheWithoutDroppingHistoricalLabels() async throws {
        let speakerA = SpeakerID(rawValue: "A")
        let speakerB = SpeakerID(rawValue: "B")
        let speakerC = SpeakerID(rawValue: "C")
        let old = TranscriptSegment(
            text: "old",
            startTime: 0,
            endTime: 0.2,
            words: [TranscriptWord(text: "old", startTime: 0, endTime: 0.2)]
        )
        let middle = TranscriptSegment(
            text: "middle",
            startTime: 1.0,
            endTime: 1.2,
            words: [TranscriptWord(text: "middle", startTime: 1.0, endTime: 1.2)]
        )
        let latest = TranscriptSegment(
            text: "latest",
            startTime: 2.0,
            endTime: 2.2,
            words: [TranscriptWord(text: "latest", startTime: 2.0, endTime: 2.2)]
        )
        let firstTranscript = Transcript(segments: [old, middle])
        let fullTranscript = Transcript(segments: [old, middle, latest])
        let initialDiarization = DiarizationResult(
            turns: [
                SpeakerTurn(speaker: speakerA, startTime: 0, endTime: 0.2),
                SpeakerTurn(speaker: speakerB, startTime: 1.0, endTime: 1.2)
            ],
            speakers: [Speaker(id: speakerA), Speaker(id: speakerB)],
            duration: 1.2
        )
        let middleAndLatestDiarization = DiarizationResult(
            turns: [
                SpeakerTurn(speaker: speakerB, startTime: 1.0, endTime: 1.2),
                SpeakerTurn(speaker: speakerC, startTime: 2.0, endTime: 2.2)
            ],
            speakers: [Speaker(id: speakerB), Speaker(id: speakerC)],
            duration: 2.2
        )
        let latestOnlyDiarization = DiarizationResult(
            turns: [SpeakerTurn(speaker: speakerC, startTime: 2.0, endTime: 2.2)],
            speakers: [Speaker(id: speakerC)],
            duration: 2.2
        )
        let analyzer = LocalSpeechAnalyzer(
            transcriber: DelayedChunkedStreamingTranscriber(
                eventsByChunk: [
                    [.snapshot(StreamingTranscriptSnapshot(stable: firstTranscript))],
                    [.snapshot(StreamingTranscriptSnapshot(stable: fullTranscript))],
                    [.snapshot(StreamingTranscriptSnapshot(stable: fullTranscript)), .completed(fullTranscript)]
                ],
                nanosecondsBeforeEvents: 10_000_000
            ),
            streamingDiarizer: RecordingStreamingDiarizer(
                recorder: AudioChunkRecorder(),
                snapshots: [
                    StreamingDiarizationSnapshot(stable: initialDiarization),
                    StreamingDiarizationSnapshot(stable: middleAndLatestDiarization),
                    StreamingDiarizationSnapshot(stable: latestOnlyDiarization)
                ]
            )
        )

        let stream = analyzer.stream(
            audio: testAudioChunks(startTimes: [0, 1.0, 2.0]),
            options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                attributionLookbackWindow: 0.5,
                attributionJitterBufferDelay: 0,
                attributionCacheRetentionWindow: 0
            ))
        )

        var lastAttributedSnapshot: StreamingTranscriptSnapshot?
        for try await event in stream {
            if case .speakerAttributedSnapshot(let snapshot) = event {
                lastAttributedSnapshot = snapshot
            }
        }

        let attributedSegments = try XCTUnwrap(lastAttributedSnapshot?.stable.segments)
        XCTAssertEqual(attributedSegments.first { $0.text == "old" }?.speaker, speakerA)
        XCTAssertEqual(attributedSegments.first { $0.text == "middle" }?.speaker, speakerB)
        XCTAssertEqual(attributedSegments.first { $0.text == "latest" }?.speaker, speakerC)
    }

    func testStreamingAnalyzerCorrectsRecentLockedAttributionWhenDiarizationRevisesSpeaker() async throws {
        let speakerA = SpeakerID(rawValue: "A")
        let speakerB = SpeakerID(rawValue: "B")
        let speakerC = SpeakerID(rawValue: "C")
        let old = TranscriptSegment(
            text: "old",
            startTime: 0,
            endTime: 0.2,
            words: [TranscriptWord(text: "old", startTime: 0, endTime: 0.2)]
        )
        let latest = TranscriptSegment(
            text: "latest",
            startTime: 2.0,
            endTime: 2.2,
            words: [TranscriptWord(text: "latest", startTime: 2.0, endTime: 2.2)]
        )
        let middle = TranscriptSegment(
            text: "middle",
            startTime: 1.0,
            endTime: 1.2,
            words: [TranscriptWord(text: "middle", startTime: 1.0, endTime: 1.2)]
        )
        let firstTranscript = Transcript(segments: [old, middle])
        let fullTranscript = Transcript(segments: [old, middle, latest])
        let initialDiarization = DiarizationResult(
            turns: [
                SpeakerTurn(speaker: speakerA, startTime: 0, endTime: 0.2),
                SpeakerTurn(speaker: speakerC, startTime: 1.0, endTime: 1.2)
            ],
            speakers: [Speaker(id: speakerA), Speaker(id: speakerC)],
            duration: 1.2
        )
        let revisedDiarization = DiarizationResult(
            turns: [
                SpeakerTurn(speaker: speakerB, startTime: 0, endTime: 0.2),
                SpeakerTurn(speaker: speakerC, startTime: 1.0, endTime: 1.2),
                SpeakerTurn(speaker: speakerC, startTime: 2.0, endTime: 2.2)
            ],
            speakers: [Speaker(id: speakerB), Speaker(id: speakerC)],
            duration: 2.2
        )
        let analyzer = LocalSpeechAnalyzer(
            transcriber: DelayedChunkedStreamingTranscriber(
                eventsByChunk: [
                    [.snapshot(StreamingTranscriptSnapshot(stable: firstTranscript))],
                    [.snapshot(StreamingTranscriptSnapshot(stable: fullTranscript)), .completed(fullTranscript)]
                ],
                nanosecondsBeforeEvents: 10_000_000
            ),
            streamingDiarizer: RecordingStreamingDiarizer(
                recorder: AudioChunkRecorder(),
                snapshots: [
                    StreamingDiarizationSnapshot(stable: initialDiarization),
                    StreamingDiarizationSnapshot(stable: revisedDiarization)
                ]
            )
        )

        let stream = analyzer.stream(
            audio: testAudioChunks(startTimes: [0, 2.0]),
            options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                attributionLookbackWindow: 0.5,
                attributionJitterBufferDelay: 0,
                lockedAttributionCorrectionWindow: 10
            ))
        )

        var lastAttributedSnapshot: StreamingTranscriptSnapshot?
        for try await event in stream {
            if case .speakerAttributedSnapshot(let snapshot) = event {
                lastAttributedSnapshot = snapshot
            }
        }

        let attributedSegments = try XCTUnwrap(lastAttributedSnapshot?.stable.segments)
        XCTAssertEqual(attributedSegments.first { $0.text == "old" }?.speaker, speakerB)
        XCTAssertEqual(attributedSegments.first { $0.text == "middle" }?.speaker, speakerC)
        XCTAssertEqual(attributedSegments.first { $0.text == "latest" }?.speaker, speakerC)
    }

    func testStreamingAnalyzerRestoresHistoricRevisionAfterAttributionCachePruning() async throws {
        let speakerA = SpeakerID(rawValue: "A")
        let speakerB = SpeakerID(rawValue: "B")
        let speakerC = SpeakerID(rawValue: "C")
        let old = TranscriptSegment(
            text: "old",
            startTime: 0,
            endTime: 0.2,
            words: [TranscriptWord(text: "old", startTime: 0, endTime: 0.2)]
        )
        let revisedOld = TranscriptSegment(
            text: "revised old",
            startTime: 0,
            endTime: 0.25,
            words: [
                TranscriptWord(text: "revised", startTime: 0, endTime: 0.12),
                TranscriptWord(text: "old", startTime: 0.12, endTime: 0.25)
            ]
        )
        let middle = TranscriptSegment(
            text: "middle",
            startTime: 1.0,
            endTime: 1.2,
            words: [TranscriptWord(text: "middle", startTime: 1.0, endTime: 1.2)]
        )
        let latest = TranscriptSegment(
            text: "latest",
            startTime: 2.0,
            endTime: 2.2,
            words: [TranscriptWord(text: "latest", startTime: 2.0, endTime: 2.2)]
        )
        let firstTranscript = Transcript(segments: [old, middle])
        let fullTranscript = Transcript(segments: [old, middle, latest])
        let revisedTranscript = Transcript(segments: [revisedOld, middle, latest])
        let initialDiarization = DiarizationResult(
            turns: [
                SpeakerTurn(speaker: speakerA, startTime: 0, endTime: 0.2),
                SpeakerTurn(speaker: speakerB, startTime: 1.0, endTime: 1.2)
            ],
            speakers: [Speaker(id: speakerA), Speaker(id: speakerB)],
            duration: 1.2
        )
        let middleAndLatestDiarization = DiarizationResult(
            turns: [
                SpeakerTurn(speaker: speakerB, startTime: 1.0, endTime: 1.2),
                SpeakerTurn(speaker: speakerC, startTime: 2.0, endTime: 2.2)
            ],
            speakers: [Speaker(id: speakerB), Speaker(id: speakerC)],
            duration: 2.2
        )
        let latestOnlyDiarization = DiarizationResult(
            turns: [SpeakerTurn(speaker: speakerC, startTime: 2.0, endTime: 2.2)],
            speakers: [Speaker(id: speakerC)],
            duration: 2.2
        )
        let analyzer = LocalSpeechAnalyzer(
            transcriber: DelayedChunkedStreamingTranscriber(
                eventsByChunk: [
                    [.snapshot(StreamingTranscriptSnapshot(stable: firstTranscript))],
                    [.snapshot(StreamingTranscriptSnapshot(stable: fullTranscript))],
                    [.snapshot(StreamingTranscriptSnapshot(stable: revisedTranscript)), .completed(revisedTranscript)]
                ],
                nanosecondsBeforeEvents: 10_000_000
            ),
            streamingDiarizer: RecordingStreamingDiarizer(
                recorder: AudioChunkRecorder(),
                snapshots: [
                    StreamingDiarizationSnapshot(stable: initialDiarization),
                    StreamingDiarizationSnapshot(stable: middleAndLatestDiarization),
                    StreamingDiarizationSnapshot(stable: latestOnlyDiarization)
                ]
            )
        )

        let stream = analyzer.stream(
            audio: testAudioChunks(startTimes: [0, 1.0, 2.0]),
            options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                attributionLookbackWindow: 0.5,
                attributionJitterBufferDelay: 0,
                attributionCacheRetentionWindow: 0
            ))
        )

        var lastAttributedSnapshot: StreamingTranscriptSnapshot?
        for try await event in stream {
            if case .speakerAttributedSnapshot(let snapshot) = event {
                lastAttributedSnapshot = snapshot
            }
        }

        let attributedSegments = try XCTUnwrap(lastAttributedSnapshot?.stable.segments)
        let revised = try XCTUnwrap(attributedSegments.first { $0.text == "revised old" })
        XCTAssertEqual(revised.speaker, speakerA)
        XCTAssertEqual(revised.words.map(\.speaker), [speakerA, speakerA])
        XCTAssertEqual(attributedSegments.first { $0.text == "middle" }?.speaker, speakerB)
        XCTAssertEqual(attributedSegments.first { $0.text == "latest" }?.speaker, speakerC)
    }

    func testStreamingAnalyzerRestoresHistoricRevisionFromLocalWordOverlap() async throws {
        let speakerA = SpeakerID(rawValue: "A")
        let speakerB = SpeakerID(rawValue: "B")
        let previousTranscript = Transcript(segments: [
            TranscriptSegment(
                text: "long speaker",
                startTime: 0,
                endTime: 10,
                words: [TranscriptWord(text: "long", startTime: 0, endTime: 10, speaker: speakerA)],
                speaker: speakerA
            ),
            TranscriptSegment(
                text: "interruption",
                startTime: 4.98,
                endTime: 5.08,
                words: [TranscriptWord(text: "interruption", startTime: 4.98, endTime: 5.08, speaker: speakerB)],
                speaker: speakerB
            )
        ])
        let revisedTranscript = Transcript(segments: [
            TranscriptSegment(
                text: "yeah",
                startTime: 5.0,
                endTime: 5.06,
                words: [TranscriptWord(text: "yeah", startTime: 5.0, endTime: 5.06)]
            )
        ])
        let analyzer = LocalSpeechAnalyzer(
            transcriber: ChunkedStreamingTranscriber(eventsByChunk: [
                [.snapshot(StreamingTranscriptSnapshot(stable: previousTranscript))],
                [.completed(revisedTranscript)]
            ])
        )

        let stream = analyzer.stream(
            audio: testAudioChunks(startTimes: [0, 5]),
            options: StreamingSpeechAnalysisOptions()
        )

        var completed: SpeechAnalysisResult?
        for try await event in stream {
            if case .completed(let result) = event {
                completed = result
            }
        }

        let segment = try XCTUnwrap(completed?.transcript?.segments.first)
        XCTAssertEqual(segment.speaker, speakerB)
        XCTAssertEqual(segment.words.first?.speaker, speakerB)
        XCTAssertEqual(completed?.diarizationStatus, .notRequested)
    }

    func testStreamingAnalyzerUsesRestorationOptionsForHistoricRevisionOverlap() async throws {
        let speaker = SpeakerID(rawValue: "A")
        let previousTranscript = Transcript(segments: [
            TranscriptSegment(
                text: "prior",
                startTime: 0,
                endTime: 0.1,
                words: [TranscriptWord(text: "prior", startTime: 0, endTime: 0.1, speaker: speaker)],
                speaker: speaker
            )
        ])
        let revisedTranscript = Transcript(segments: [
            TranscriptSegment(
                text: "revised",
                startTime: 0.06,
                endTime: 0.16,
                words: [TranscriptWord(text: "revised", startTime: 0.06, endTime: 0.16)]
            )
        ])

        func completedTranscript(
            restorationOptions: SpeakerAttributionRestorationOptions
        ) async throws -> Transcript? {
            let analyzer = LocalSpeechAnalyzer(
                transcriber: ChunkedStreamingTranscriber(eventsByChunk: [
                    [.snapshot(StreamingTranscriptSnapshot(stable: previousTranscript))],
                    [.completed(revisedTranscript)]
                ]),
                streamingDiarizer: RecordingStreamingDiarizer(
                    recorder: AudioChunkRecorder(),
                    snapshots: [
                        StreamingDiarizationSnapshot(),
                        StreamingDiarizationSnapshot()
                    ]
                )
            )
            let stream = analyzer.stream(
                audio: testAudioChunks(startTimes: [0, 0.1]),
                options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                    attributionJitterBufferDelay: 0,
                    attributionRestorationOptions: restorationOptions
                ))
            )

            var completed: SpeechAnalysisResult?
            for try await event in stream {
                if case .completed(let result) = event {
                    completed = result
                }
            }
            return completed?.transcript
        }

        let defaultTranscript = try await completedTranscript(restorationOptions: SpeakerAttributionRestorationOptions())
        XCTAssertNil(defaultTranscript?.segments.first?.speaker)

        let tunedTranscript = try await completedTranscript(restorationOptions: SpeakerAttributionRestorationOptions(
            minimumWordCoverage: 0.3,
            minimumSegmentCoverage: 0.3
        ))
        XCTAssertEqual(tunedTranscript?.segments.first?.speaker, speaker)
        XCTAssertEqual(tunedTranscript?.segments.first?.words.first?.speaker, speaker)
    }

    func testStreamingAnalyzerJitterBufferDefersTailAttribution() async throws {
        let speaker = SpeakerID(rawValue: "A")
        let transcript = Transcript(segments: [
            TranscriptSegment(
                text: "ready",
                startTime: 0,
                endTime: 0.2,
                words: [TranscriptWord(text: "ready", startTime: 0, endTime: 0.2)]
            ),
            TranscriptSegment(
                text: "tail",
                startTime: 0.8,
                endTime: 1.0,
                words: [TranscriptWord(text: "tail", startTime: 0.8, endTime: 1.0)]
            )
        ])
        let diarization = DiarizationResult(
            turns: [SpeakerTurn(speaker: speaker, startTime: 0, endTime: 1.0)],
            speakers: [Speaker(id: speaker)],
            duration: 1.0
        )
        let analyzer = LocalSpeechAnalyzer(
            transcriber: ChunkedStreamingTranscriber(eventsByChunk: [
                [.snapshot(StreamingTranscriptSnapshot(stable: transcript))]
            ]),
            streamingDiarizer: RecordingStreamingDiarizer(
                recorder: AudioChunkRecorder(),
                snapshots: [StreamingDiarizationSnapshot(stable: diarization)]
            )
        )

        let stream = analyzer.stream(
            audio: testAudioChunks(startTimes: [0]),
            options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                attributionJitterBufferDelay: 0.3
            ))
        )

        var lastAttributedSnapshot: StreamingTranscriptSnapshot?
        for try await event in stream {
            if case .speakerAttributedSnapshot(let snapshot) = event {
                lastAttributedSnapshot = snapshot
            }
        }

        let attributedSegments = try XCTUnwrap(lastAttributedSnapshot?.stable.segments)
        XCTAssertEqual(attributedSegments.first { $0.text == "ready" }?.speaker, speaker)
        XCTAssertNil(attributedSegments.first { $0.text == "tail" }?.speaker)
    }

    func testStreamingAnalyzerClampsExcessiveJitterBufferDelay() async throws {
        let speaker = SpeakerID(rawValue: "A")
        let transcript = Transcript(segments: [
            TranscriptSegment(
                text: "ready",
                startTime: 0,
                endTime: 0.2,
                words: [TranscriptWord(text: "ready", startTime: 0, endTime: 0.2)]
            ),
            TranscriptSegment(
                text: "tail",
                startTime: 0.8,
                endTime: 1.0,
                words: [TranscriptWord(text: "tail", startTime: 0.8, endTime: 1.0)]
            )
        ])
        let diarization = DiarizationResult(
            turns: [SpeakerTurn(speaker: speaker, startTime: 0, endTime: 1.0)],
            speakers: [Speaker(id: speaker)],
            duration: 1.0
        )
        let analyzer = LocalSpeechAnalyzer(
            transcriber: ChunkedStreamingTranscriber(eventsByChunk: [
                [.snapshot(StreamingTranscriptSnapshot(stable: transcript))]
            ]),
            streamingDiarizer: RecordingStreamingDiarizer(
                recorder: AudioChunkRecorder(),
                snapshots: [StreamingDiarizationSnapshot(stable: diarization)]
            )
        )

        let stream = analyzer.stream(
            audio: testAudioChunks(startTimes: [0]),
            options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                attributionJitterBufferDelay: 100
            ))
        )

        var lastAttributedSnapshot: StreamingTranscriptSnapshot?
        for try await event in stream {
            if case .speakerAttributedSnapshot(let snapshot) = event {
                lastAttributedSnapshot = snapshot
            }
        }

        let attributedSegments = try XCTUnwrap(lastAttributedSnapshot?.stable.segments)
        XCTAssertEqual(attributedSegments.first { $0.text == "ready" }?.speaker, speaker)
        XCTAssertNil(attributedSegments.first { $0.text == "tail" }?.speaker)
    }

    func testStreamingAnalyzerAllowsLargeConfiguredJitterBufferDelay() async throws {
        let speaker = SpeakerID(rawValue: "A")
        let transcript = Transcript(
            segments: [
                TranscriptSegment(
                    text: "ready",
                    startTime: 0,
                    endTime: 1,
                    words: [TranscriptWord(text: "ready", startTime: 0, endTime: 1)]
                ),
                TranscriptSegment(
                    text: "remote tail",
                    startTime: 23,
                    endTime: 24,
                    words: [
                        TranscriptWord(text: "remote", startTime: 23, endTime: 23.5),
                        TranscriptWord(text: "tail", startTime: 23.5, endTime: 24)
                    ]
                )
            ],
            duration: 30
        )
        let diarization = DiarizationResult(
            turns: [SpeakerTurn(speaker: speaker, startTime: 0, endTime: 30)],
            speakers: [Speaker(id: speaker)],
            duration: 30
        )
        let analyzer = LocalSpeechAnalyzer(
            transcriber: ChunkedStreamingTranscriber(eventsByChunk: [
                [.snapshot(StreamingTranscriptSnapshot(stable: transcript))]
            ]),
            streamingDiarizer: RecordingStreamingDiarizer(
                recorder: AudioChunkRecorder(),
                snapshots: [StreamingDiarizationSnapshot(stable: diarization)]
            )
        )

        let stream = analyzer.stream(
            audio: testAudioChunks(startTimes: [0]),
            options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                attributionJitterBufferDelay: 10,
                maximumAttributionJitterBufferDelay: 20
            ))
        )

        var lastAttributedSnapshot: StreamingTranscriptSnapshot?
        for try await event in stream {
            if case .speakerAttributedSnapshot(let snapshot) = event {
                lastAttributedSnapshot = snapshot
            }
        }

        let attributedSegments = try XCTUnwrap(lastAttributedSnapshot?.stable.segments)
        XCTAssertEqual(attributedSegments.first { $0.text == "ready" }?.speaker, speaker)
        XCTAssertNil(attributedSegments.first { $0.text == "remote tail" }?.speaker)
    }

    func testStreamingAnalyzerFanOutPropagatesInputErrorToBothConsumers() async throws {
        let asrRecorder = AudioChunkRecorder()
        let diarizationRecorder = AudioChunkRecorder()
        let analyzer = LocalSpeechAnalyzer(
            transcriber: RecordingStreamingTranscriber(recorder: asrRecorder, events: []),
            streamingDiarizer: RecordingStreamingDiarizer(recorder: diarizationRecorder, snapshots: [])
        )
        let stream = analyzer.stream(
            audio: failingAudioChunks(),
            options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                attributionJitterBufferDelay: 0
            ))
        )

        do {
            for try await _ in stream {}
            XCTFail("Expected input stream error to propagate.")
        } catch StreamingFanOutTestError.input {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let asrChunks = await asrRecorder.recordedChunks()
        let diarizationChunks = await diarizationRecorder.recordedChunks()
        XCTAssertEqual(asrChunks.map(\.startTime), [0])
        XCTAssertEqual(diarizationChunks.map(\.startTime), [0])
    }

    func testStreamingAnalyzerFanOutFailsWhenConsumerBacklogExceeded() async throws {
        let analyzer = LocalSpeechAnalyzer(
            transcriber: RecordingStreamingTranscriber(recorder: AudioChunkRecorder(), events: []),
            streamingDiarizer: StalledStreamingDiarizer()
        )
        let stream = analyzer.stream(
            audio: testAudioChunks(startTimes: Array(stride(from: 0.0, to: 1.0, by: 0.05))),
            options: StreamingSpeechAnalysisOptions(
                diarization: StreamingDiarizationRequest(attributionJitterBufferDelay: 0),
                audioFanOutBufferLimit: 4
            )
        )

        do {
            for try await _ in stream {}
            XCTFail("Expected fan-out backlog overflow to fail the stream.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("fell behind"))
        }
    }

    func testStreamingAnalyzerCanDropBackloggedDiarizationAndContinueTranscription() async throws {
        let transcript = Transcript(segments: [
            TranscriptSegment(text: "transcription survives", startTime: 0, endTime: 0.5)
        ])
        let asrRecorder = AudioChunkRecorder()
        let analyzer = LocalSpeechAnalyzer(
            transcriber: RecordingStreamingTranscriber(
                recorder: asrRecorder,
                events: [.completed(transcript)]
            ),
            streamingDiarizer: StalledStreamingDiarizer()
        )
        let stream = analyzer.stream(
            audio: pacedTestAudioChunks(startTimes: Array(stride(from: 0.0, to: 1.0, by: 0.05))),
            options: StreamingSpeechAnalysisOptions(
                diarization: StreamingDiarizationRequest(attributionJitterBufferDelay: 0),
                audioFanOutBufferLimit: 4,
                backlogPolicy: .dropDiarization
            )
        )

        var sawDropDiagnostic = false
        var completed: SpeechAnalysisResult?
        for try await event in stream {
            switch event {
            case .transcription(.diagnostic(let diagnostic)):
                sawDropDiagnostic = diagnostic.code == .diarizationDropped
            case .completed(let result):
                completed = result
            case .transcription, .diarization, .speakerAttributedSnapshot:
                break
            }
        }

        let asrChunks = await asrRecorder.recordedChunks()
        XCTAssertEqual(asrChunks.count, 20)
        XCTAssertTrue(sawDropDiagnostic)
        XCTAssertEqual(completed?.transcript, transcript)
        XCTAssertNil(completed?.diarization)
        XCTAssertEqual(completed?.diarizationStatus, .dropped)
        XCTAssertTrue(completed?.diagnostics.contains { $0.code == .diarizationDropped } == true)
    }

    func testStreamingAnalyzerIgnoresLateDiarizationAfterSoftDrop() async throws {
        let speaker = SpeakerID(rawValue: "late")
        let transcript = Transcript(segments: [
            TranscriptSegment(text: "transcription only", startTime: 0, endTime: 0.5)
        ])
        let lateSnapshot = StreamingDiarizationSnapshot(stable: DiarizationResult(
            turns: [SpeakerTurn(speaker: speaker, startTime: 0, endTime: 0.5)],
            speakers: [Speaker(id: speaker)],
            duration: 0.5
        ))
        let analyzer = LocalSpeechAnalyzer(
            transcriber: RecordingStreamingTranscriber(
                recorder: AudioChunkRecorder(),
                events: [.completed(transcript)]
            ),
            streamingDiarizer: StalledEmittingStreamingDiarizer(snapshot: lateSnapshot)
        )
        let stream = analyzer.stream(
            audio: pacedTestAudioChunks(startTimes: Array(stride(from: 0.0, to: 1.0, by: 0.05))),
            options: StreamingSpeechAnalysisOptions(
                diarization: StreamingDiarizationRequest(attributionJitterBufferDelay: 0),
                audioFanOutBufferLimit: 4,
                backlogPolicy: .dropDiarization
            )
        )

        var sawLateDiarization = false
        var completed: SpeechAnalysisResult?
        for try await event in stream {
            switch event {
            case .diarization, .speakerAttributedSnapshot:
                sawLateDiarization = true
            case .completed(let result):
                completed = result
            case .transcription:
                break
            }
        }

        XCTAssertFalse(sawLateDiarization)
        XCTAssertEqual(completed?.transcript, transcript)
        XCTAssertNil(completed?.diarization)
        XCTAssertEqual(completed?.diarizationStatus, .dropped)
    }

    func testStreamingAnalyzerCancelsDiarizationWhenConsumerStops() async throws {
        let probe = StreamTerminationProbe()
        let speaker = SpeakerID(rawValue: "cancelled")
        let snapshot = StreamingDiarizationSnapshot(stable: DiarizationResult(
            turns: [SpeakerTurn(speaker: speaker, startTime: 0, endTime: 0.5)],
            speakers: [Speaker(id: speaker)],
            duration: 0.5
        ))
        let analyzer = LocalSpeechAnalyzer(
            transcriber: RecordingStreamingTranscriber(recorder: AudioChunkRecorder(), events: []),
            streamingDiarizer: RepeatingStreamingDiarizer(probe: probe, snapshot: snapshot)
        )

        do {
            let stream = analyzer.stream(
                audio: pacedTestAudioChunks(startTimes: Array(stride(from: 0.0, to: 10.0, by: 0.05))),
                options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                    attributionJitterBufferDelay: 0
                ))
            )
            var iterator = stream.makeAsyncIterator()
            let firstEvent = try await iterator.next()
            XCTAssertNotNil(firstEvent)
        }

        let didTerminate = await probe.waitForTermination()
        XCTAssertTrue(didTerminate)
    }

    func testStreamingAnalyzerDeduplicatesIdenticalDiarizationSnapshots() async throws {
        let speaker = SpeakerID(rawValue: "speaker_0")
        let transcript = Transcript(segments: [
            TranscriptSegment(text: "hello world", startTime: 0.0, endTime: 1.0)
        ])
        let repeatedDiarization = StreamingDiarizationSnapshot(stable: DiarizationResult(
            turns: [SpeakerTurn(speaker: speaker, startTime: 0.0, endTime: 1.0)],
            speakers: [Speaker(id: speaker)],
            duration: 1.0
        ))
        let analyzer = LocalSpeechAnalyzer(
            transcriber: RecordingStreamingTranscriber(
                recorder: AudioChunkRecorder(),
                events: [
                    .snapshot(StreamingTranscriptSnapshot(stable: transcript)),
                    .completed(transcript)
                ]
            ),
            streamingDiarizer: MockStreamingSpeakerDiarizer(snapshots: [
                repeatedDiarization,
                repeatedDiarization,
                repeatedDiarization,
                repeatedDiarization
            ])
        )

        let stream = analyzer.stream(
            audio: pacedTestAudioChunks(startTimes: [0.0, 0.1, 0.2]),
            options: StreamingSpeechAnalysisOptions(
                diarization: StreamingDiarizationRequest(attributionJitterBufferDelay: 0)
            )
        )

        var attributedSnapshots: [StreamingTranscriptSnapshot] = []
        for try await event in stream {
            if case .speakerAttributedSnapshot(let snapshot) = event {
                attributedSnapshots.append(snapshot)
            }
        }

        // Identical repeated diarization snapshots must not spam duplicate speakerAttributedSnapshot events.
        XCTAssertLessThanOrEqual(attributedSnapshots.count, 2)
        XCTAssertEqual(attributedSnapshots.last?.stable.segments.first?.speaker, speaker)
    }

    func testStreamingAnalyzerResamplesHighRateStereoOnceBeforeFanOut() async throws {
        let asrRecorder = AudioChunkRecorder()
        let diarizationRecorder = AudioChunkRecorder()
        let analyzer = LocalSpeechAnalyzer(
            transcriber: RecordingStreamingTranscriber(recorder: asrRecorder, events: []),
            streamingDiarizer: RecordingStreamingDiarizer(recorder: diarizationRecorder, snapshots: [])
        )

        let stereo48k = AsyncThrowingStream<AudioChunk, Error> { continuation in
            for index in 0..<4 {
                let frameCount = 4_800 // 100 ms @ 48 kHz
                var interleaved = [Float](repeating: 0, count: frameCount * 2)
                for frame in 0..<frameCount {
                    let t = Double(index * frameCount + frame) / 48_000.0
                    let value = Float(sin(2.0 * .pi * 440.0 * t) * 0.25)
                    interleaved[frame * 2] = value
                    interleaved[frame * 2 + 1] = value
                }
                continuation.yield(AudioChunk(
                    samples: interleaved,
                    sampleRate: 48_000,
                    channelCount: 2,
                    startTime: Double(index) * 0.1,
                    duration: 0.1
                ))
            }
            continuation.finish()
        }

        let stream = analyzer.stream(
            audio: stereo48k,
            options: StreamingSpeechAnalysisOptions(
                diarization: StreamingDiarizationRequest(attributionJitterBufferDelay: 0)
            )
        )
        for try await _ in stream {}

        let asrChunks = await asrRecorder.recordedChunks()
        let diarizationChunks = await diarizationRecorder.recordedChunks()
        XCTAssertFalse(asrChunks.isEmpty)
        XCTAssertEqual(asrChunks.count, diarizationChunks.count)
        XCTAssertTrue(asrChunks.allSatisfy { $0.sampleRate == 16_000 && $0.channelCount == 1 })
        XCTAssertTrue(diarizationChunks.allSatisfy { $0.sampleRate == 16_000 && $0.channelCount == 1 })
    }

    func testStreamingAnalyzerPreservesSegmentOrderAndDoesNotDuplicateOverlappingLockedSegments() async throws {
        let speakerA = SpeakerID(rawValue: "A")
        let seg1 = TranscriptSegment(text: "In their defense,", startTime: 0.2, endTime: 1.0)
        let seg2 = TranscriptSegment(text: "the recruitment", startTime: 0.1, endTime: 1.2)
        let seg3 = TranscriptSegment(text: "ads for ICE", startTime: 0.1, endTime: 1.2)
        let seg4 = TranscriptSegment(text: "read Are you a catastrophic failure?", startTime: 2.0, endTime: 2.5)

        let firstTranscript = Transcript(segments: [seg1, seg2, seg3])
        let fullTranscript = Transcript(segments: [seg1, seg2, seg3, seg4])
        let diarization = DiarizationResult(
            turns: [SpeakerTurn(speaker: speakerA, startTime: 0.0, endTime: 2.6)],
            speakers: [Speaker(id: speakerA)],
            duration: 2.6
        )

        let analyzer = LocalSpeechAnalyzer(
            transcriber: DelayedChunkedStreamingTranscriber(
                eventsByChunk: [
                    [.snapshot(StreamingTranscriptSnapshot(stable: firstTranscript))],
                    [.snapshot(StreamingTranscriptSnapshot(stable: fullTranscript)), .completed(fullTranscript)]
                ],
                nanosecondsBeforeEvents: 10_000_000
            ),
            streamingDiarizer: RecordingStreamingDiarizer(
                recorder: AudioChunkRecorder(),
                snapshots: [
                    StreamingDiarizationSnapshot(stable: diarization),
                    StreamingDiarizationSnapshot(stable: diarization)
                ]
            )
        )

        let stream = analyzer.stream(
            audio: testAudioChunks(startTimes: [0, 2.0]),
            options: StreamingSpeechAnalysisOptions(diarization: StreamingDiarizationRequest(
                attributionLookbackWindow: 0.5,
                attributionJitterBufferDelay: 0
            ))
        )

        var lastAttributedSnapshot: StreamingTranscriptSnapshot?
        for try await event in stream {
            if case .speakerAttributedSnapshot(let snapshot) = event {
                lastAttributedSnapshot = snapshot
            }
        }

        let segments = try XCTUnwrap(lastAttributedSnapshot?.stable.segments)
        XCTAssertEqual(
            segments.map(\.text),
            ["In their defense,", "the recruitment", "ads for ICE", "read Are you a catastrophic failure?"]
        )
        XCTAssertEqual(segments.map(\.id), [seg1.id, seg2.id, seg3.id, seg4.id])
        XCTAssertTrue(segments.allSatisfy { $0.speaker == speakerA })
    }

    func testEngineRegistersDiarizerForAnalyzerConstruction() async {
        let engine = LocalSpeechEngine()
        let speaker = SpeakerID(rawValue: "A")
        let diarization = DiarizationResult(
            turns: [SpeakerTurn(speaker: speaker, startTime: 0, endTime: 0.5)],
            speakers: [Speaker(id: speaker)],
            duration: 0.5,
            backend: SpeechBackendDescriptor(kind: .mock, displayName: "Mock Diarizer")
        )

        let initialDiarizer = await engine.activeDiarizer()
        XCTAssertNil(initialDiarizer)

        await engine.registerDiarizer(MockSpeakerDiarizer(result: diarization))
        await engine.registerStreamingDiarizer(MockStreamingSpeakerDiarizer(snapshots: [
            StreamingDiarizationSnapshot(stable: diarization)
        ]))

        let activeDiarizer = await engine.activeDiarizer()
        let activeStreamingDiarizer = await engine.activeStreamingDiarizer()
        XCTAssertNotNil(activeDiarizer)
        XCTAssertNotNil(activeStreamingDiarizer)
        let analyzer = await engine.makeAnalyzer()
        XCTAssertNotNil(analyzer as LocalSpeechAnalyzer?)
    }

    func testInstalledSelectionRoutesToWhisperProvider() async throws {
        let root = try makeTemporaryDirectory()
        let source = root.appendingPathComponent("ggml-base.en.bin")
        try Data("fake".utf8).write(to: source)

        let library = SpeechModelLibrary(root: root.appendingPathComponent("SpeechModels", isDirectory: true))
        let importResult = try await library.importFile(at: source, displayName: "Base")
        let model = importResult.model
        let engine = LocalSpeechEngine()
        let loaded = try await engine.load(
            selection: .installed(model.id),
            from: library,
            options: SpeechLoadOptions(preload: false)
        )
        let currentSelection = await engine.currentSelection()

        XCTAssertEqual(loaded.selection, .installed(model.id))
        XCTAssertEqual(loaded.backend.kind, .whisperCpp)
        XCTAssertEqual(currentSelection, .installed(model.id))
    }

    func testDiarizationAutoEnablesWordTimestampsWhenSupportedByLoadedEngine() async throws {
        let root = try makeTemporaryDirectory()
        let source = root.appendingPathComponent("ggml-base.en.bin")
        try Data("fake".utf8).write(to: source)

        let library = SpeechModelLibrary(root: root.appendingPathComponent("SpeechModels", isDirectory: true))
        let importResult = try await library.importFile(at: source, displayName: "Base")
        let engine = LocalSpeechEngine()
        _ = try await engine.load(
            selection: .installed(importResult.model.id),
            from: library,
            options: SpeechLoadOptions(preload: false)
        )

        let defaultOptions = TranscriptionOptions()
        XCTAssertEqual(defaultOptions.timestampMode, .segments)

        let upgradedWordLevel = await resolvedTranscriptionOptionsForDiarization(
            defaultOptions,
            policy: .preferStandardWordLevel,
            transcriber: engine
        )
        XCTAssertEqual(upgradedWordLevel.timestampMode, .words)

        let keptSegmentLevel = await resolvedTranscriptionOptionsForDiarization(
            defaultOptions,
            policy: .segmentLargestOverlap,
            transcriber: engine
        )
        XCTAssertEqual(keptSegmentLevel.timestampMode, .segments)

        let keptWhenNoDiarization = await resolvedTranscriptionOptionsForDiarization(
            defaultOptions,
            policy: nil,
            transcriber: engine
        )
        XCTAssertEqual(keptWhenNoDiarization.timestampMode, .segments)
    }

    func testLoadDoesNotRefreshLibraryForInstalledSelection() async throws {
        let root = try makeTemporaryDirectory()
        let modelsRoot = root.appendingPathComponent("SpeechModels", isDirectory: true)
        let library = SpeechModelLibrary(root: modelsRoot)
        let id = try createMetadataFreeModel(in: modelsRoot)
        let engine = LocalSpeechEngine()

        do {
            _ = try await engine.load(
                selection: .installed(id),
                from: library,
                options: SpeechLoadOptions(preload: false)
            )
            XCTFail("Expected load to use the cached library state.")
        } catch LocalSpeechEngineError.installedModelNotFound(let missingID) {
            XCTAssertEqual(missingID, id)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testCapabilitiesDifferentiateInstalledAndSystemProviders() async throws {
        let root = try makeTemporaryDirectory()
        let source = root.appendingPathComponent("ggml-base.en.bin")
        try Data("fake".utf8).write(to: source)
        let library = SpeechModelLibrary(root: root.appendingPathComponent("SpeechModels", isDirectory: true))
        let importResult = try await library.importFile(at: source, displayName: "Base")
        let model = importResult.model

        let installed = await LocalSpeechEngine.capabilities(for: .installed(model.id), in: library)
        let system = await LocalSpeechEngine.capabilities(for: .system(.appleSpeech), in: library)

        XCTAssertTrue(installed.supportsTranslation)
        XCTAssertTrue(installed.supportsWordTimestamps)
        XCTAssertFalse(system.supportsTranslation)
        XCTAssertTrue(system.supportsWordTimestamps)
    }

    func testLoadPlanReturnsNilForInvalidStorageValue() async throws {
        let root = try makeTemporaryDirectory()
        let library = SpeechModelLibrary(root: root.appendingPathComponent("SpeechModels", isDirectory: true))

        let plan = await LocalSpeechEngine.loadPlan(from: "bad", in: library)

        XCTAssertNil(plan)
    }

    func testLoadPlanRefreshesInstalledModelsOnDemand() async throws {
        let root = try makeTemporaryDirectory()
        let modelsRoot = root.appendingPathComponent("SpeechModels", isDirectory: true)
        let library = SpeechModelLibrary(root: modelsRoot)
        let id = try createMetadataFreeModel(in: modelsRoot)

        let plan = await LocalSpeechEngine.loadPlan(from: id.uuidString, in: library)

        XCTAssertEqual(plan?.selection, .installed(id))
        XCTAssertEqual(plan?.displayName, "ggml-base.en")
        XCTAssertEqual(plan?.availability, .available)
        XCTAssertEqual(plan?.capabilities, .whisperCppDefault)
    }

    func testLoadPlanCanUseCachedLibraryOnly() async throws {
        let root = try makeTemporaryDirectory()
        let modelsRoot = root.appendingPathComponent("SpeechModels", isDirectory: true)
        let library = SpeechModelLibrary(root: modelsRoot)
        let id = try createMetadataFreeModel(in: modelsRoot)

        let missing = await LocalSpeechEngine.loadPlan(
            from: id.uuidString,
            in: library,
            refreshingLibrary: false
        )
        XCTAssertNil(missing)

        _ = await library.refresh()
        let cached = await LocalSpeechEngine.loadPlan(
            from: id.uuidString,
            in: library,
            refreshingLibrary: false
        )
        XCTAssertEqual(cached?.selection, .installed(id))
    }

    func testPipelineLoadPlanValidatesTranscriptionAndDiarizationSelections() async throws {
        let root = try makeTemporaryDirectory()
        let modelsRoot = root.appendingPathComponent("SpeechModels", isDirectory: true)
        let library = SpeechModelLibrary(root: modelsRoot)
        let id = try createMetadataFreeModel(in: modelsRoot)
        let selection = SpeechPipelineSelection(
            transcription: .installed(id),
            diarization: SpeechDiarizationSelection(
                file: .fluidAudio(.offline),
                streaming: .fluidAudio(.streamingSortformer)
            )
        )

        let plan = await LocalSpeechEngine.pipelineLoadPlan(
            from: selection.storageValue,
            in: library,
            diarizationPlanner: MockDiarizationModelLoadPlanner(plans: [
                .fluidAudio(.offline): DiarizationModelLoadPlan(
                    selection: .fluidAudio(.offline),
                    displayName: "Offline",
                    capabilities: .fileOnly,
                    availability: .available
                ),
                .fluidAudio(.streamingSortformer): DiarizationModelLoadPlan(
                    selection: .fluidAudio(.streamingSortformer),
                    displayName: "Sortformer",
                    capabilities: .streamingOnly,
                    availability: .available
                )
            ])
        )

        XCTAssertEqual(plan?.selection, selection)
        XCTAssertEqual(plan?.transcription.selection, .installed(id))
        XCTAssertEqual(plan?.fileDiarization?.displayName, "Offline")
        XCTAssertEqual(plan?.streamingDiarization?.displayName, "Sortformer")
        XCTAssertTrue(plan?.capabilities.supportsFileDiarization == true)
        XCTAssertTrue(plan?.capabilities.supportsStreamingDiarization == true)
        XCTAssertEqual(plan?.availability, .available)
    }

    func testPipelineLoadPlanAcceptsLegacyTranscriptionOnlyStorage() async throws {
        let root = try makeTemporaryDirectory()
        let modelsRoot = root.appendingPathComponent("SpeechModels", isDirectory: true)
        let library = SpeechModelLibrary(root: modelsRoot)
        let id = try createMetadataFreeModel(in: modelsRoot)

        let plan = await LocalSpeechEngine.pipelineLoadPlan(from: id.uuidString, in: library)

        XCTAssertEqual(plan?.selection.transcription, .installed(id))
        XCTAssertNil(plan?.selection.diarization.file)
        XCTAssertNil(plan?.selection.diarization.streaming)
        XCTAssertFalse(plan?.capabilities.supportsFileDiarization == true)
        XCTAssertFalse(plan?.capabilities.supportsStreamingDiarization == true)
    }

    func testPipelineLoadPlanRejectsDiarizationSelectionsWithWrongCapability() async throws {
        let root = try makeTemporaryDirectory()
        let modelsRoot = root.appendingPathComponent("SpeechModels", isDirectory: true)
        let library = SpeechModelLibrary(root: modelsRoot)
        let id = try createMetadataFreeModel(in: modelsRoot)
        let selection = SpeechPipelineSelection(
            transcription: .installed(id),
            diarization: SpeechDiarizationSelection(file: .fluidAudio(.streamingSortformer))
        )

        let plan = await LocalSpeechEngine.pipelineLoadPlan(from: selection.storageValue, in: library)

        XCTAssertNil(plan)
    }

    func testPipelineLoadPlanReportsDiarizationAssetDownloadRequired() async throws {
        let root = try makeTemporaryDirectory()
        let modelsRoot = root.appendingPathComponent("SpeechModels", isDirectory: true)
        let library = SpeechModelLibrary(root: modelsRoot)
        let id = try createMetadataFreeModel(in: modelsRoot)
        let selection = SpeechPipelineSelection(
            transcription: .installed(id),
            diarization: SpeechDiarizationSelection(file: .fluidAudio(.offline))
        )

        let plan = await LocalSpeechEngine.pipelineLoadPlan(
            from: selection.storageValue,
            in: library,
            diarizationPlanner: MockDiarizationModelLoadPlanner(plans: [
                .fluidAudio(.offline): DiarizationModelLoadPlan(
                    selection: .fluidAudio(.offline),
                    displayName: "Offline",
                    capabilities: .fileOnly,
                    availability: .unavailable(.assetDownloadRequired)
                )
            ])
        )

        XCTAssertEqual(plan?.availability, .unavailable(.assetDownloadRequired))
        XCTAssertEqual(plan?.fileDiarization?.availability, .unavailable(.assetDownloadRequired))
    }

    func testLoadPlanReturnsNilForDeletedInstalledSelection() async throws {
        let root = try makeTemporaryDirectory()
        let source = root.appendingPathComponent("ggml-base.en.bin")
        try Data("fake".utf8).write(to: source)
        let modelsRoot = root.appendingPathComponent("SpeechModels", isDirectory: true)
        let library = SpeechModelLibrary(root: modelsRoot)
        let importResult = try await library.importFile(at: source, displayName: "Base")
        let model = importResult.model
        try FileManager.default.removeItem(at: modelsRoot.appendingPathComponent(model.id.uuidString, isDirectory: true))

        let plan = await LocalSpeechEngine.loadPlan(from: model.id.uuidString, in: library)

        XCTAssertNil(plan)
    }

    func testLoadPlanResolvesOnlyLoadPlannableSystemSelection() async throws {
        let root = try makeTemporaryDirectory()
        let library = SpeechModelLibrary(root: root.appendingPathComponent("SpeechModels", isDirectory: true))
        let locale = Locale(identifier: "en_US")
        let options = await LocalSpeechEngine.systemModelOptions(locale: locale)
        let option = options.first { $0.selection == .system(.appleSpeech) }

        let plan = await LocalSpeechEngine.loadPlan(
            from: SpeechSystemModelID.appleSpeech.rawValue,
            in: library,
            locale: locale
        )

        switch option?.availability {
        case .available, .unavailable(.assetDownloadRequired):
            XCTAssertEqual(plan?.selection, option?.selection)
            XCTAssertEqual(plan?.displayName, option?.displayName)
            XCTAssertEqual(plan?.capabilities, option?.capabilities)
            XCTAssertEqual(plan?.availability, option?.availability)
        case .unavailable, nil:
            XCTAssertNil(plan)
        }
    }

    func testSystemModelOptionsUseStorageIDs() async {
        let options = await LocalSpeechEngine.systemModelOptions(locale: Locale(identifier: "en_US"))
        for option in options {
            XCTAssertEqual(option.id, option.selection.storageValue)
        }
    }

    func testFluidAudioCapabilitiesAndLoadPlans() async throws {
        let root = try makeTemporaryDirectory()
        let library = SpeechModelLibrary(root: root.appendingPathComponent("SpeechModels", isDirectory: true))
        let isolatedFluidRoot = root.appendingPathComponent("FluidAudioASR", isDirectory: true)

        let parakeetV3Caps = await LocalSpeechEngine.capabilities(for: .fluidAudio(.parakeetTDTv3), in: library)
        let parakeetEOUCaps = await LocalSpeechEngine.capabilities(for: .fluidAudio(.parakeetEOU), in: library)
        let cohereNanoCaps = await LocalSpeechEngine.capabilities(for: .fluidAudio(.cohereTranscribe2Nano), in: library)
        let cohereFullCaps = await LocalSpeechEngine.capabilities(for: .fluidAudio(.cohereTranscribe2), in: library)
        let nemotronCaps = await LocalSpeechEngine.capabilities(for: .fluidAudio(.nemotronUnified), in: library)
        let nemotronLiteCaps = await LocalSpeechEngine.capabilities(for: .fluidAudio(.nemotronTranscribeLite), in: library)
        let senseVoiceCaps = await LocalSpeechEngine.capabilities(for: .fluidAudio(.senseVoice), in: library)

        XCTAssertTrue(parakeetV3Caps.supportsWordTimestamps)
        XCTAssertTrue(parakeetV3Caps.supportsLanguageDetection)
        XCTAssertTrue(parakeetV3Caps.supportsCoreMLAcceleration)
        XCTAssertFalse(parakeetV3Caps.supportsTranslation)

        XCTAssertFalse(parakeetEOUCaps.supportsWordTimestamps)
        XCTAssertTrue(parakeetEOUCaps.supportsLiveTranscription)

        XCTAssertFalse(cohereNanoCaps.supportsWordTimestamps)
        XCTAssertTrue(cohereNanoCaps.supportsLanguageDetection)
        XCTAssertEqual(cohereNanoCaps.supportedLanguages.count, 14)
        XCTAssertEqual(cohereFullCaps, cohereNanoCaps)

        XCTAssertTrue(nemotronCaps.supportsWordTimestamps)
        XCTAssertTrue(nemotronCaps.supportsLanguageDetection)

        XCTAssertTrue(nemotronLiteCaps.supportsWordTimestamps)
        XCTAssertTrue(nemotronLiteCaps.supportsCoreMLAcceleration)

        XCTAssertFalse(senseVoiceCaps.supportsWordTimestamps)
        XCTAssertTrue(senseVoiceCaps.supportsLanguageDetection)

        let fluidOptions = LocalSpeechEngine.fluidAudioModelOptions()
        let combinedOptions = await LocalSpeechEngine.providerModelOptions(locale: Locale(identifier: "en_US"))
        XCTAssertGreaterThanOrEqual(combinedOptions.count, fluidOptions.count)

        #if arch(arm64)
        let loadPlan = await LocalSpeechEngine.loadPlan(
            from: FluidAudioASRModelID.parakeetTDTv3.rawValue,
            in: library
        )
        XCTAssertEqual(loadPlan?.selection, .fluidAudio(.parakeetTDTv3))
        XCTAssertEqual(loadPlan?.capabilities, .fluidAudioParakeetTDTv3Default)

        let pipelineSelection = SpeechPipelineSelection(
            transcription: .fluidAudio(.parakeetTDTv3),
            diarization: SpeechDiarizationSelection(
                file: .fluidAudio(.offline),
                streaming: .fluidAudio(.streamingSortformer)
            )
        )
        let pipelinePlan = await LocalSpeechEngine.pipelineLoadPlan(
            from: pipelineSelection.storageValue,
            in: library
        )
        XCTAssertEqual(pipelinePlan?.selection, pipelineSelection)
        XCTAssertEqual(pipelinePlan?.transcription.selection, .fluidAudio(.parakeetTDTv3))
        XCTAssertTrue(pipelinePlan?.capabilities.supportsFileDiarization == true)
        XCTAssertTrue(pipelinePlan?.capabilities.supportsStreamingDiarization == true)
        #endif

        let engine = LocalSpeechEngine()
        do {
            _ = try await engine.load(
                selection: .fluidAudio(.parakeetEOU),
                from: library,
                options: SpeechLoadOptions(
                    installSystemAssetsIfNeeded: false,
                    installFluidAudioAssetsIfNeeded: false,
                    fluidAudioModelsDirectory: isolatedFluidRoot
                )
            )
            XCTFail("Expected load to fail when assets are missing and installFluidAudioAssetsIfNeeded is false")
        } catch LocalSpeechEngineError.providerFailed {
        }
    }

    private func testAudioChunks(startTimes: [TimeInterval] = [0, 0.1]) -> AsyncThrowingStream<AudioChunk, Error> {
        AsyncThrowingStream<AudioChunk, Error> { continuation in
            for startTime in startTimes {
                continuation.yield(AudioChunk(
                    samples: Array(repeating: 0.05, count: 1_600),
                    sampleRate: 16_000,
                    channelCount: 1,
                    startTime: startTime,
                    duration: 0.1
                ))
            }
            continuation.finish()
        }
    }

    private func failingAudioChunks() -> AsyncThrowingStream<AudioChunk, Error> {
        AsyncThrowingStream<AudioChunk, Error> { continuation in
            continuation.yield(AudioChunk(
                samples: Array(repeating: 0.05, count: 1_600),
                sampleRate: 16_000,
                channelCount: 1,
                startTime: 0,
                duration: 0.1
            ))
            continuation.finish(throwing: StreamingFanOutTestError.input)
        }
    }

    private func pacedTestAudioChunks(
        startTimes: [TimeInterval],
        nanosecondsBetweenChunks: UInt64 = 5_000_000
    ) -> AsyncThrowingStream<AudioChunk, Error> {
        AsyncThrowingStream<AudioChunk, Error> { continuation in
            let task = Task {
                do {
                    for startTime in startTimes {
                        continuation.yield(AudioChunk(
                            samples: Array(repeating: 0.05, count: 1_600),
                            sampleRate: 16_000,
                            channelCount: 1,
                            startTime: startTime,
                            duration: 0.1
                        ))
                        try await Task.sleep(nanoseconds: nanosecondsBetweenChunks)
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

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CarbocationLocalSpeechRuntimeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func createMetadataFreeModel(in modelsRoot: URL, filename: String = "ggml-base.en.bin") throws -> UUID {
        let id = UUID()
        let directory = modelsRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("fake".utf8).write(to: directory.appendingPathComponent(filename))
        return id
    }
}

private actor AudioChunkRecorder {
    private var chunks: [AudioChunk] = []

    func record(_ chunk: AudioChunk) {
        chunks.append(chunk)
    }

    func recordedChunks() -> [AudioChunk] {
        chunks
    }
}

private enum StreamingFanOutTestError: Error {
    case input
}

private enum FileRoutingTestError: Error {
    case unexpectedAudioPath
}

private struct FileOnlyTranscriber: SpeechTranscriber {
    var transcript: Transcript

    func transcribe(file url: URL, options: TranscriptionOptions) async throws -> Transcript {
        _ = url
        _ = options
        return transcript
    }

    func transcribe(audio: PreparedAudio, options: TranscriptionOptions) async throws -> Transcript {
        _ = audio
        _ = options
        throw FileRoutingTestError.unexpectedAudioPath
    }

    func stream(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        options: StreamingTranscriptionOptions
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        _ = audio
        _ = options
        return AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }
}

private struct FileOnlySpeakerDiarizer: SpeakerDiarizer {
    var result: DiarizationResult

    func diarize(file url: URL, options: DiarizationOptions) async throws -> DiarizationResult {
        _ = url
        try options.validate()
        return result
    }

    func diarize(audio: PreparedAudio, options: DiarizationOptions) async throws -> DiarizationResult {
        _ = audio
        _ = options
        throw FileRoutingTestError.unexpectedAudioPath
    }
}

private struct RecordingStreamingTranscriber: SpeechTranscriber {
    var recorder: AudioChunkRecorder
    var events: [TranscriptEvent]

    func transcribe(file url: URL, options: TranscriptionOptions) async throws -> Transcript {
        _ = url
        _ = options
        return Transcript()
    }

    func transcribe(audio: PreparedAudio, options: TranscriptionOptions) async throws -> Transcript {
        _ = audio
        _ = options
        return Transcript()
    }

    func stream(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        options: StreamingTranscriptionOptions
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        let recorder = recorder
        let events = events
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    _ = options
                    for try await chunk in audio {
                        try Task.checkCancellation()
                        await recorder.record(chunk)
                    }
                    for event in events {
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

private struct ChunkedStreamingTranscriber: SpeechTranscriber {
    var eventsByChunk: [[TranscriptEvent]]

    func transcribe(file url: URL, options: TranscriptionOptions) async throws -> Transcript {
        _ = url
        _ = options
        return Transcript()
    }

    func transcribe(audio: PreparedAudio, options: TranscriptionOptions) async throws -> Transcript {
        _ = audio
        _ = options
        return Transcript()
    }

    func stream(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        options: StreamingTranscriptionOptions
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        let eventsByChunk = eventsByChunk
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    _ = options
                    var index = 0
                    for try await _ in audio {
                        try Task.checkCancellation()
                        if index < eventsByChunk.count {
                            for event in eventsByChunk[index] {
                                continuation.yield(event)
                            }
                        }
                        index += 1
                    }
                    while index < eventsByChunk.count {
                        for event in eventsByChunk[index] {
                            continuation.yield(event)
                        }
                        index += 1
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

private struct DelayedChunkedStreamingTranscriber: SpeechTranscriber {
    var eventsByChunk: [[TranscriptEvent]]
    var nanosecondsBeforeEvents: UInt64

    func transcribe(file url: URL, options: TranscriptionOptions) async throws -> Transcript {
        _ = url
        _ = options
        return Transcript()
    }

    func transcribe(audio: PreparedAudio, options: TranscriptionOptions) async throws -> Transcript {
        _ = audio
        _ = options
        return Transcript()
    }

    func stream(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        options: StreamingTranscriptionOptions
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        let eventsByChunk = eventsByChunk
        let nanosecondsBeforeEvents = nanosecondsBeforeEvents
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    _ = options
                    var index = 0
                    for try await _ in audio {
                        try Task.checkCancellation()
                        if nanosecondsBeforeEvents > 0 {
                            try await Task.sleep(nanoseconds: nanosecondsBeforeEvents)
                        }
                        if index < eventsByChunk.count {
                            for event in eventsByChunk[index] {
                                continuation.yield(event)
                            }
                        }
                        index += 1
                    }
                    while index < eventsByChunk.count {
                        if nanosecondsBeforeEvents > 0 {
                            try await Task.sleep(nanoseconds: nanosecondsBeforeEvents)
                        }
                        for event in eventsByChunk[index] {
                            continuation.yield(event)
                        }
                        index += 1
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

private struct RecordingStreamingDiarizer: StreamingSpeakerDiarizer {
    var recorder: AudioChunkRecorder
    var snapshots: [StreamingDiarizationSnapshot]

    func stream(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        options: StreamingDiarizationOptions
    ) -> AsyncThrowingStream<StreamingDiarizationSnapshot, Error> {
        let recorder = recorder
        let snapshots = snapshots
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try options.options.validate()
                    var index = 0
                    for try await chunk in audio {
                        try Task.checkCancellation()
                        await recorder.record(chunk)
                        if index < snapshots.count {
                            continuation.yield(snapshots[index])
                        }
                        index += 1
                    }
                    while index < snapshots.count {
                        continuation.yield(snapshots[index])
                        index += 1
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

private struct StalledStreamingDiarizer: StreamingSpeakerDiarizer {
    func stream(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        options: StreamingDiarizationOptions
    ) -> AsyncThrowingStream<StreamingDiarizationSnapshot, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try options.options.validate()
                    try await Task.sleep(nanoseconds: 200_000_000)
                    for try await _ in audio {
                        try Task.checkCancellation()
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

private struct MockDiarizationModelLoadPlanner: DiarizationModelLoadPlanning {
    var plans: [DiarizationModelSelection: DiarizationModelLoadPlan]

    func loadPlan(for selection: DiarizationModelSelection) async -> DiarizationModelLoadPlan? {
        plans[selection]
    }
}

private struct StalledEmittingStreamingDiarizer: StreamingSpeakerDiarizer {
    var snapshot: StreamingDiarizationSnapshot

    func stream(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        options: StreamingDiarizationOptions
    ) -> AsyncThrowingStream<StreamingDiarizationSnapshot, Error> {
        let snapshot = snapshot
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try options.options.validate()
                    try await Task.sleep(nanoseconds: 200_000_000)
                    for try await _ in audio {
                        try Task.checkCancellation()
                    }
                    continuation.yield(snapshot)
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

private actor StreamTerminationProbe {
    private var didTerminate = false

    func markTerminated() {
        didTerminate = true
    }

    func waitForTermination() async -> Bool {
        for _ in 0..<50 {
            if didTerminate {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return didTerminate
    }
}

private struct RepeatingStreamingDiarizer: StreamingSpeakerDiarizer {
    var probe: StreamTerminationProbe
    var snapshot: StreamingDiarizationSnapshot

    func stream(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        options: StreamingDiarizationOptions
    ) -> AsyncThrowingStream<StreamingDiarizationSnapshot, Error> {
        let probe = probe
        let snapshot = snapshot
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try options.options.validate()
                    for try await _ in audio {
                        try Task.checkCancellation()
                        continuation.yield(snapshot)
                    }
                    while !Task.isCancelled {
                        continuation.yield(snapshot)
                        try await Task.sleep(nanoseconds: 10_000_000)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                Task {
                    await probe.markTerminated()
                }
            }
        }
    }
}
