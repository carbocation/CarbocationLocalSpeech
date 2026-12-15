import CarbocationLocalSpeech
@testable import CarbocationLocalSpeechUI
import XCTest

final class CarbocationLocalSpeechUITests: XCTestCase {
    func testDefaultAppleSpeechLabelIsBuiltIn() {
        let option = SpeechSystemModelOption(
            selection: .system(.appleSpeech),
            displayName: "Apple Speech",
            subtitle: "Built-in",
            systemImageName: "waveform.and.mic",
            capabilities: .appleSpeechDefault,
            availability: .available
        )

        let label = SpeechModelPickerLabelPolicy.default.systemProviderLabel(for: option)
        XCTAssertEqual(label?.title, "Built In")
        XCTAssertEqual(label?.tone, .secondary)
    }

    func testDefaultFluidAudioProviderLabels() {
        let parakeetV3 = FluidAudioASRModelCatalog.parakeetTDTv3.option(availability: .available)
        let parakeetEOU = FluidAudioASRModelCatalog.parakeetEOU.option(availability: .unavailable(.assetDownloadRequired))
        let cohereNano = FluidAudioASRModelCatalog.cohereTranscribe2Nano.option(availability: .available)
        let cohereFull = FluidAudioASRModelCatalog.cohereTranscribe2.option(availability: .available)
        let nemotron = FluidAudioASRModelCatalog.nemotronUnified.option(availability: .available)
        let nemotronLite = FluidAudioASRModelCatalog.nemotronTranscribeLite.option(availability: .available)
        let senseVoice = FluidAudioASRModelCatalog.senseVoice.option(availability: .available)

        XCTAssertEqual(
            SpeechModelPickerLabelPolicy.default.systemProviderLabel(for: parakeetV3)?.title,
            "Fast ANE"
        )
        XCTAssertEqual(
            SpeechModelPickerLabelPolicy.default.systemProviderLabel(for: parakeetEOU)?.title,
            "Low Latency"
        )
        XCTAssertEqual(
            SpeechModelPickerLabelPolicy.default.systemProviderLabel(for: cohereNano)?.title,
            "450M Multilingual"
        )
        XCTAssertEqual(
            SpeechModelPickerLabelPolicy.default.systemProviderLabel(for: cohereFull)?.title,
            "2B Multilingual"
        )
        XCTAssertEqual(
            SpeechModelPickerLabelPolicy.default.systemProviderLabel(for: nemotron)?.title,
            "Unified ANE"
        )
        XCTAssertEqual(
            SpeechModelPickerLabelPolicy.default.systemProviderLabel(for: nemotronLite)?.title,
            "40ms CTC"
        )
        XCTAssertEqual(
            SpeechModelPickerLabelPolicy.default.systemProviderLabel(for: senseVoice)?.title,
            "CJK + Multilingual"
        )
    }

    func testRecommendedInstalledLabelsApplyOnlyToCuratedModels() {
        let curatedSmall = CuratedSpeechModel(
            id: "small",
            displayName: "Small",
            subtitle: "",
            variant: "small.en",
            languageScope: .englishOnly,
            approxSizeBytes: 1,
            recommendedRAMGB: 8,
            recommendation: .bestLiveEnglish
        )
        let curatedLargeV2 = CuratedSpeechModel(
            id: "large-v2",
            displayName: "Large v2",
            subtitle: "",
            variant: "large-v2",
            languageScope: .multilingual,
            approxSizeBytes: 3_090_000_000,
            recommendedRAMGB: 16,
            recommendation: .bestFile
        )
        let installed = InstalledSpeechModel(
            displayName: "Small",
            variant: "small.en",
            languageScope: .englishOnly,
            assets: [SpeechModelAsset(role: .primaryWeights, relativePath: "ggml-small.en.bin", sizeBytes: 1)],
            source: .curated
        )
        let imported = InstalledSpeechModel(
            displayName: "Small Imported",
            variant: "small.en",
            languageScope: .englishOnly,
            assets: [SpeechModelAsset(role: .primaryWeights, relativePath: "ggml-small.en.bin", sizeBytes: 1)],
            source: .imported
        )
        let installedLargeV2 = InstalledSpeechModel(
            displayName: "Large v2",
            variant: "large-v2",
            languageScope: .multilingual,
            assets: [SpeechModelAsset(role: .primaryWeights, relativePath: "ggml-large-v2.bin", sizeBytes: 1)],
            source: .curated
        )

        XCTAssertTrue(SpeechModelPickerLabelPolicy.installedModel(installed, matches: curatedSmall))
        XCTAssertFalse(SpeechModelPickerLabelPolicy.installedModel(imported, matches: curatedSmall))

        let recommendedInstalled = SpeechModelPickerLabelPolicy.recommendedInstalledCuratedModels(
            installedModels: [installed, installedLargeV2],
            curatedModels: [curatedSmall, curatedLargeV2]
        )
        XCTAssertEqual(recommendedInstalled.map(\.id), ["small", "large-v2"])
    }

    func testManualRecommendationLabelsApplyToCuratedDownloadModels() {
        let curatedSmall = CuratedSpeechModel(
            id: "small",
            displayName: "Small",
            subtitle: "",
            variant: "small.en",
            languageScope: .englishOnly,
            approxSizeBytes: 1,
            recommendedRAMGB: 8
        )
        let curatedLargeV2 = CuratedSpeechModel(
            id: "large-v2",
            displayName: "Large v2",
            subtitle: "",
            variant: "large-v2",
            languageScope: .multilingual,
            approxSizeBytes: 3_090_000_000,
            recommendedRAMGB: 16,
            recommendation: .bestFile
        )

        let label = SpeechModelPickerLabelPolicy.default.curatedModelLabel(for: curatedLargeV2)
        let nonRecommendedLabel = SpeechModelPickerLabelPolicy.default.curatedModelLabel(for: curatedSmall)

        XCTAssertEqual(label?.title, "Best for Files")
        XCTAssertEqual(label?.tone, .accent)
        XCTAssertNil(nonRecommendedLabel)
    }

    func testRecommendedInstalledModelsFollowManualCatalogRecommendations() {
        let largeV2 = CuratedSpeechModel(
            id: "large-v2",
            displayName: "Large v2",
            subtitle: "",
            variant: "large-v2",
            languageScope: .multilingual,
            approxSizeBytes: 3_090_000_000,
            recommendedRAMGB: 16,
            recommendation: .bestFile
        )
        let largeTurbo = CuratedSpeechModel(
            id: "large-v3-turbo",
            displayName: "Large Turbo",
            subtitle: "",
            variant: "large-v3-turbo",
            languageScope: .multilingual,
            approxSizeBytes: 1_620_000_000,
            recommendedRAMGB: 16,
            recommendation: .bestLiveMultilingual
        )
        let installedLargeV2 = InstalledSpeechModel(
            displayName: "Large v2",
            variant: "large-v2",
            languageScope: .multilingual,
            assets: [SpeechModelAsset(role: .primaryWeights, relativePath: "ggml-large-v2.bin", sizeBytes: 1)],
            source: .curated
        )
        let installedLargeTurbo = InstalledSpeechModel(
            displayName: "Large Turbo",
            variant: "large-v3-turbo",
            languageScope: .multilingual,
            assets: [SpeechModelAsset(role: .primaryWeights, relativePath: "ggml-large-v3-turbo.bin", sizeBytes: 1)],
            source: .curated
        )

        let best = SpeechModelPickerLabelPolicy.bestInstalledCuratedModel(
            forPhysicalMemoryBytes: 48 * 1_073_741_824,
            installedModels: [installedLargeV2, installedLargeTurbo],
            curatedModels: [largeV2, largeTurbo]
        )

        XCTAssertEqual(best?.id, "large-v3-turbo")
    }

    func testDiarizationDefaultsEditorSuppliesDefaultsForLegacySelection() {
        let editor = SpeechPipelineDiarizationDefaultsEditor(
            selection: .off,
            defaultFileSelection: .fluidAudio(.offline),
            defaultStreamingSelection: .fluidAudio(.streamingSortformer)
        )

        XCTAssertEqual(editor.fileSelection, .fluidAudio(.offline))
        XCTAssertEqual(editor.streamingSelection, .fluidAudio(.streamingSortformer))
        XCTAssertEqual(
            editor.normalizedSelection,
            SpeechDiarizationSelection(
                file: .fluidAudio(.offline),
                streaming: .fluidAudio(.streamingSortformer)
            )
        )
    }

    func testDiarizationDefaultsEditorChangingFilePreservesStreamingSelection() {
        let editor = SpeechPipelineDiarizationDefaultsEditor(
            selection: SpeechDiarizationSelection(streaming: .fluidAudio(.streamingLSEEND)),
            defaultFileSelection: .fluidAudio(.offline),
            defaultStreamingSelection: .fluidAudio(.streamingSortformer)
        )

        XCTAssertEqual(
            editor.settingFileSelection(.fluidAudio(.offline)),
            SpeechDiarizationSelection(
                file: .fluidAudio(.offline),
                streaming: .fluidAudio(.streamingLSEEND)
            )
        )
    }

    func testDiarizationDefaultsEditorChangingStreamingPreservesFileSelection() {
        let editor = SpeechPipelineDiarizationDefaultsEditor(
            selection: SpeechDiarizationSelection(file: .fluidAudio(.offline)),
            defaultFileSelection: .fluidAudio(.offline),
            defaultStreamingSelection: .fluidAudio(.streamingSortformer)
        )

        XCTAssertEqual(
            editor.settingStreamingSelection(.fluidAudio(.streamingLSEEND)),
            SpeechDiarizationSelection(
                file: .fluidAudio(.offline),
                streaming: .fluidAudio(.streamingLSEEND)
            )
        )
    }

    func testLiveTranscriptDebugSnapshotBuildsReadableCommittedTranscript() {
        let events: [TranscriptEvent] = [
            .progress(TranscriptionProgress(processedDuration: 0.8)),
            .stats(TranscriptionStats(audioDuration: 0.8, processingDuration: 0.2, realTimeFactor: 0.25, segmentCount: 2)),
            .snapshot(StreamingTranscriptSnapshot(stable: Transcript(segments: [
                TranscriptSegment(text: " hello ", startTime: 0.0, endTime: 0.4),
                TranscriptSegment(text: "world", startTime: 0.4, endTime: 0.8)
            ])))
        ]

        let snapshot = LiveTranscriptDebugSnapshot(events: events)

        XCTAssertEqual(snapshot.transcriptText, "hello world")
        XCTAssertEqual(snapshot.stableText, "hello world")
        XCTAssertEqual(snapshot.stableDisplayText, "[?] hello world")
        XCTAssertEqual(snapshot.volatileText, "")
        XCTAssertEqual(snapshot.latestDisplayText, "[?] world")
        XCTAssertEqual(snapshot.latestText, "world")
        XCTAssertEqual(snapshot.latestTimeRange, "0.40-0.80")
        XCTAssertEqual(snapshot.segmentCount, 2)
        XCTAssertEqual(snapshot.processedDuration, 0.8)
        XCTAssertEqual(snapshot.realTimeFactor, 0.25)
    }

    func testLiveTranscriptDebugSnapshotShowsPartialUntilCommit() {
        let events: [TranscriptEvent] = [
            .snapshot(StreamingTranscriptSnapshot(volatile: Transcript(segments: [
                TranscriptSegment(text: "hel", startTime: 0.0, endTime: 0.2)
            ]))),
            .snapshot(StreamingTranscriptSnapshot(volatile: Transcript(segments: [
                TranscriptSegment(text: "hello wor", startTime: 0.0, endTime: 0.6)
            ])))
        ]

        let partialSnapshot = LiveTranscriptDebugSnapshot(events: events)

        XCTAssertEqual(partialSnapshot.transcriptText, "hello wor")
        XCTAssertEqual(partialSnapshot.stableText, "")
        XCTAssertEqual(partialSnapshot.volatileText, "hello wor")
        XCTAssertEqual(partialSnapshot.volatileDisplayText, "[?] hello wor")
        XCTAssertEqual(partialSnapshot.latestDisplayText, "[?] hello wor")
        XCTAssertEqual(partialSnapshot.latestText, "hello wor")
        XCTAssertEqual(partialSnapshot.latestTimeRange, "0.00-0.60")
        XCTAssertTrue(partialSnapshot.hasVolatileText)
        XCTAssertEqual(partialSnapshot.segmentCount, 0)

        let committedSnapshot = LiveTranscriptDebugSnapshot(events: events + [
            .snapshot(StreamingTranscriptSnapshot(stable: Transcript(segments: [
                TranscriptSegment(text: "hello world", startTime: 0.0, endTime: 0.8)
            ])))
        ])

        XCTAssertEqual(committedSnapshot.transcriptText, "hello world")
        XCTAssertEqual(committedSnapshot.stableText, "hello world")
        XCTAssertEqual(committedSnapshot.stableDisplayText, "[?] hello world")
        XCTAssertEqual(committedSnapshot.volatileText, "")
        XCTAssertEqual(committedSnapshot.latestText, "hello world")
        XCTAssertFalse(committedSnapshot.hasVolatileText)
        XCTAssertEqual(committedSnapshot.segmentCount, 1)
    }

    func testLiveTranscriptDebugSnapshotUsesProviderSnapshot() {
        let committed = TranscriptSegment(text: "hello", startTime: 0.0, endTime: 0.4)
        let volatile = TranscriptSegment(text: "world", startTime: 0.4, endTime: 0.8)

        let snapshot = LiveTranscriptDebugSnapshot(events: [
            .snapshot(StreamingTranscriptSnapshot(
                stable: Transcript(segments: [committed]),
                volatile: Transcript(segments: [volatile]),
                volatileRange: TranscriptTimeRange(startTime: 0.4, endTime: 0.8)
            ))
        ])

        XCTAssertEqual(snapshot.transcriptText, "hello world")
        XCTAssertEqual(snapshot.stableText, "hello")
        XCTAssertEqual(snapshot.stableDisplayText, "[?] hello")
        XCTAssertEqual(snapshot.volatileText, "world")
        XCTAssertEqual(snapshot.volatileDisplayText, "[?] world")
        XCTAssertEqual(snapshot.latestDisplayText, "[?] world")
        XCTAssertEqual(snapshot.latestText, "world")
        XCTAssertTrue(snapshot.hasVolatileText)
        XCTAssertEqual(snapshot.segmentCount, 1)
    }

    func testLiveTranscriptDebugSnapshotLabelsSpeakerAttributedDisplayText() {
        let firstID = UUID()
        let secondID = UUID()
        var snapshot = LiveTranscriptDebugSnapshot(events: [
            .snapshot(StreamingTranscriptSnapshot(stable: Transcript(segments: [
                TranscriptSegment(id: firstID, text: "hello", startTime: 0.0, endTime: 0.4),
                TranscriptSegment(id: secondID, text: "world", startTime: 0.4, endTime: 0.8)
            ])))
        ])

        XCTAssertEqual(snapshot.stableText, "hello world")
        XCTAssertEqual(snapshot.stableDisplayText, "[?] hello world")

        snapshot.apply(StreamingTranscriptSnapshot(stable: Transcript(segments: [
            TranscriptSegment(
                id: firstID,
                text: "hello",
                startTime: 0.0,
                endTime: 0.4,
                speaker: SpeakerID(rawValue: "speaker_0")
            ),
            TranscriptSegment(
                id: secondID,
                text: "world",
                startTime: 0.4,
                endTime: 0.8,
                speaker: SpeakerID(rawValue: "speaker_1")
            )
        ])))

        XCTAssertEqual(snapshot.transcriptText, "hello world")
        XCTAssertEqual(snapshot.stableText, "hello world")
        XCTAssertEqual(snapshot.stableDisplayText, "[Speaker 0] hello [Speaker 1] world")
        XCTAssertEqual(snapshot.latestDisplayText, "[Speaker 1] world")
    }

    func testLiveTranscriptDebugSnapshotUpdatesUnattributedStableBadgeWithoutDuplicatingText() {
        let segmentID = UUID()
        var snapshot = LiveTranscriptDebugSnapshot(events: [
            .snapshot(StreamingTranscriptSnapshot(stable: Transcript(segments: [
                TranscriptSegment(id: segmentID, text: "hello", startTime: 0.0, endTime: 0.4)
            ])))
        ])

        XCTAssertEqual(snapshot.stableText, "hello")
        XCTAssertEqual(snapshot.stableDisplayText, "[?] hello")

        snapshot.apply(StreamingTranscriptSnapshot(stable: Transcript(segments: [
            TranscriptSegment(
                id: segmentID,
                text: "hello",
                startTime: 0.0,
                endTime: 0.4,
                speaker: SpeakerID(rawValue: "speaker_0")
            )
        ])))

        XCTAssertEqual(snapshot.transcriptText, "hello")
        XCTAssertEqual(snapshot.stableText, "hello")
        XCTAssertEqual(snapshot.stableDisplayText, "[Speaker 0] hello")
        XCTAssertEqual(snapshot.latestDisplayText, "[Speaker 0] hello")
        XCTAssertEqual(snapshot.segmentCount, 1)
    }

    func testLiveTranscriptDebugSnapshotUpdatesStableSpeakerBadgeWithoutDuplicatingText() {
        let segmentID = UUID()
        var snapshot = LiveTranscriptDebugSnapshot(events: [
            .snapshot(StreamingTranscriptSnapshot(stable: Transcript(segments: [
                TranscriptSegment(
                    id: segmentID,
                    text: "hello",
                    startTime: 0.0,
                    endTime: 0.4,
                    speaker: SpeakerID(rawValue: "speaker_0")
                )
            ])))
        ])

        XCTAssertEqual(snapshot.stableDisplayText, "[Speaker 0] hello")

        snapshot.apply(StreamingTranscriptSnapshot(stable: Transcript(segments: [
            TranscriptSegment(
                id: segmentID,
                text: "hello",
                startTime: 0.0,
                endTime: 0.4,
                speaker: SpeakerID(rawValue: "speaker_1")
            )
        ])))

        XCTAssertEqual(snapshot.transcriptText, "hello")
        XCTAssertEqual(snapshot.stableText, "hello")
        XCTAssertEqual(snapshot.stableDisplayText, "[Speaker 1] hello")
        XCTAssertEqual(snapshot.latestDisplayText, "[Speaker 1] hello")
        XCTAssertEqual(snapshot.segmentCount, 1)
    }

    func testLiveTranscriptDebugSnapshotInsertsSpeakerBadgeWhenCollapsedRunSplits() {
        let speakerOne = SpeakerID(rawValue: "speaker_1")
        let speakerTwo = SpeakerID(rawValue: "speaker_2")
        let firstID = UUID()
        let secondID = UUID()
        let thirdID = UUID()
        var snapshot = LiveTranscriptDebugSnapshot(events: [
            .snapshot(StreamingTranscriptSnapshot(stable: Transcript(segments: [
                TranscriptSegment(id: firstID, text: "But why", startTime: 0.0, endTime: 0.4, speaker: speakerOne),
                TranscriptSegment(id: secondID, text: "do you think that", startTime: 0.4, endTime: 0.8, speaker: speakerOne),
                TranscriptSegment(id: thirdID, text: "I love you so much?", startTime: 0.8, endTime: 1.2, speaker: speakerOne)
            ])))
        ])

        XCTAssertEqual(
            snapshot.stableDisplayText,
            "[Speaker 1] But why do you think that I love you so much?"
        )

        snapshot.apply(StreamingTranscriptSnapshot(stable: Transcript(segments: [
            TranscriptSegment(id: firstID, text: "But why", startTime: 0.0, endTime: 0.4, speaker: speakerOne),
            TranscriptSegment(id: secondID, text: "do you think that", startTime: 0.4, endTime: 0.8, speaker: speakerOne),
            TranscriptSegment(id: thirdID, text: "I love you so much?", startTime: 0.8, endTime: 1.2, speaker: speakerTwo)
        ])))

        XCTAssertEqual(snapshot.stableText, "But why do you think that I love you so much?")
        XCTAssertEqual(
            snapshot.stableDisplayText,
            "[Speaker 1] But why do you think that [Speaker 2] I love you so much?"
        )
        XCTAssertEqual(snapshot.latestDisplayText, "[Speaker 2] I love you so much?")
    }

    func testLiveTranscriptDebugSnapshotSuppressesRepeatedSpeakerBadgesAfterRebuild() {
        let speaker = SpeakerID(rawValue: "speaker_0")
        let firstID = UUID()
        let secondID = UUID()
        let thirdID = UUID()
        var snapshot = LiveTranscriptDebugSnapshot(events: [
            .snapshot(StreamingTranscriptSnapshot(stable: Transcript(segments: [
                TranscriptSegment(id: firstID, text: "first", startTime: 0.0, endTime: 0.4),
                TranscriptSegment(id: secondID, text: "second", startTime: 0.4, endTime: 0.8),
                TranscriptSegment(id: thirdID, text: "third", startTime: 0.8, endTime: 1.2)
            ])))
        ])

        XCTAssertEqual(snapshot.stableDisplayText, "[?] first second third")

        snapshot.apply(StreamingTranscriptSnapshot(stable: Transcript(segments: [
            TranscriptSegment(id: firstID, text: "first", startTime: 0.0, endTime: 0.4, speaker: speaker),
            TranscriptSegment(id: secondID, text: "second", startTime: 0.4, endTime: 0.8, speaker: speaker),
            TranscriptSegment(id: thirdID, text: "third", startTime: 0.8, endTime: 1.2, speaker: speaker)
        ])))

        XCTAssertEqual(snapshot.stableText, "first second third")
        XCTAssertEqual(snapshot.stableDisplayText, "[Speaker 0] first second third")
        XCTAssertEqual(snapshot.latestDisplayText, "[Speaker 0] third")
    }

    func testLiveTranscriptDebugSnapshotCompletedTranscriptCanUpdateSpeakerBadges() {
        let segmentID = UUID()
        var snapshot = LiveTranscriptDebugSnapshot(events: [
            .snapshot(StreamingTranscriptSnapshot(stable: Transcript(segments: [
                TranscriptSegment(id: segmentID, text: "hello", startTime: 0.0, endTime: 0.4)
            ])))
        ])

        snapshot.apply(.completed(Transcript(segments: [
            TranscriptSegment(
                id: segmentID,
                text: "hello",
                startTime: 0.0,
                endTime: 0.4,
                speaker: SpeakerID(rawValue: "speaker_0")
            )
        ])))

        XCTAssertEqual(snapshot.transcriptText, "hello")
        XCTAssertEqual(snapshot.stableDisplayText, "[Speaker 0] hello")
        XCTAssertEqual(snapshot.volatileText, "")
    }

    func testLiveTranscriptDebugSnapshotMarksUnattributedGapsBetweenSameSpeaker() {
        let speaker = SpeakerID(rawValue: "speaker_0")
        let snapshot = LiveTranscriptDebugSnapshot(events: [
            .snapshot(StreamingTranscriptSnapshot(stable: Transcript(segments: [
                TranscriptSegment(text: "hello", startTime: 0.0, endTime: 0.4, speaker: speaker),
                TranscriptSegment(text: "gap", startTime: 0.4, endTime: 0.8),
                TranscriptSegment(text: "again", startTime: 0.8, endTime: 1.2, speaker: speaker)
            ])))
        ])

        XCTAssertEqual(snapshot.stableText, "hello gap again")
        XCTAssertEqual(snapshot.stableDisplayText, "[Speaker 0] hello [?] gap [Speaker 0] again")
        XCTAssertEqual(snapshot.latestDisplayText, "[Speaker 0] again")
    }

    func testLiveTranscriptDebugSnapshotCoalescesConsecutiveUnattributedLabels() {
        let speaker = SpeakerID(rawValue: "speaker_0")

        let leadingUnattributed = LiveTranscriptDebugSnapshot(events: [
            .snapshot(StreamingTranscriptSnapshot(stable: Transcript(segments: [
                TranscriptSegment(text: "first", startTime: 0.0, endTime: 0.4),
                TranscriptSegment(text: "second", startTime: 0.4, endTime: 0.8),
                TranscriptSegment(text: "hello", startTime: 0.8, endTime: 1.2, speaker: speaker)
            ])))
        ])

        XCTAssertEqual(leadingUnattributed.stableDisplayText, "[?] first second [Speaker 0] hello")

        let trailingUnattributed = LiveTranscriptDebugSnapshot(events: [
            .snapshot(StreamingTranscriptSnapshot(stable: Transcript(segments: [
                TranscriptSegment(text: "hello", startTime: 0.0, endTime: 0.4, speaker: speaker),
                TranscriptSegment(text: "gap", startTime: 0.4, endTime: 0.8),
                TranscriptSegment(text: "more", startTime: 0.8, endTime: 1.2)
            ])))
        ])

        XCTAssertEqual(trailingUnattributed.stableDisplayText, "[Speaker 0] hello [?] gap more")
        XCTAssertEqual(trailingUnattributed.latestDisplayText, "[?] more")
    }

    func testLiveTranscriptDebugSnapshotUnattributedLabelsMatchIncrementalAppendAndRebuild() {
        let speaker = SpeakerID(rawValue: "speaker_0")
        let firstID = UUID()
        let secondID = UUID()
        let thirdID = UUID()

        var incremental = LiveTranscriptDebugSnapshot()
        incremental.apply(StreamingTranscriptSnapshot(stable: Transcript(segments: [
            TranscriptSegment(id: firstID, text: "hello", startTime: 0.0, endTime: 0.4, speaker: speaker)
        ])))
        incremental.apply(StreamingTranscriptSnapshot(stable: Transcript(segments: [
            TranscriptSegment(id: firstID, text: "hello", startTime: 0.0, endTime: 0.4, speaker: speaker),
            TranscriptSegment(id: secondID, text: "gap", startTime: 0.4, endTime: 0.8)
        ])))
        incremental.apply(StreamingTranscriptSnapshot(stable: Transcript(segments: [
            TranscriptSegment(id: firstID, text: "hello", startTime: 0.0, endTime: 0.4, speaker: speaker),
            TranscriptSegment(id: secondID, text: "gap", startTime: 0.4, endTime: 0.8),
            TranscriptSegment(id: thirdID, text: "again", startTime: 0.8, endTime: 1.2, speaker: speaker)
        ])))

        var rebuilt = LiveTranscriptDebugSnapshot(events: [
            .snapshot(StreamingTranscriptSnapshot(stable: Transcript(segments: [
                TranscriptSegment(text: "stale", startTime: 0.0, endTime: 0.1)
            ])))
        ])
        rebuilt.apply(StreamingTranscriptSnapshot(stable: Transcript(segments: [
            TranscriptSegment(id: firstID, text: "hello", startTime: 0.0, endTime: 0.4, speaker: speaker),
            TranscriptSegment(id: secondID, text: "gap", startTime: 0.4, endTime: 0.8),
            TranscriptSegment(id: thirdID, text: "again", startTime: 0.8, endTime: 1.2, speaker: speaker)
        ])))

        XCTAssertEqual(incremental.stableDisplayText, "[Speaker 0] hello [?] gap [Speaker 0] again")
        XCTAssertEqual(rebuilt.stableDisplayText, incremental.stableDisplayText)
    }

    func testAudioInputMeterAndSilenceBannerInstantiateCleanly() {
        var monitor = AudioInputSilenceMonitor(silenceDurationThreshold: 3.0)
        monitor.record(AudioLevel(rms: 0, peak: 0, time: 0.0))
        monitor.record(AudioLevel(rms: 0, peak: 0, time: 3.5))

        let meter = AudioInputLevelMeterView(
            sourceLabel: "System Audio",
            systemImageName: "speaker.wave.2.fill",
            monitor: monitor,
            isActive: true
        )
        let banner = AudioInputSilenceWarningBanner(
            title: "System Audio is silent",
            message: "No desktop playback audio detected.",
            actionTitle: "Switch to Microphone",
            actionSystemImageName: "mic.fill",
            action: {}
        )
        let debugView = LiveTranscriptDebugView(
            eventDescriptions: [],
            snapshot: LiveTranscriptDebugSnapshot(),
            emptyStateMessage: "Listening to System Audio (desktop playback)..."
        )

        XCTAssertEqual(meter.sourceLabel, "System Audio")
        XCTAssertTrue(meter.monitor.isSustainedSilence)
        XCTAssertEqual(banner.actionTitle, "Switch to Microphone")
        _ = debugView
    }

    func testLiveTranscriptDebugSnapshotOmitsUnattributedPrefixInLiveBubble() {
        let unattributed = LiveTranscriptDebugSnapshot(events: [
            .snapshot(StreamingTranscriptSnapshot(
                stable: Transcript(segments: [
                    TranscriptSegment(text: "hello", startTime: 0, endTime: 0.4, speaker: SpeakerID(rawValue: "speaker_0"))
                ]),
                volatile: Transcript(segments: [
                    TranscriptSegment(text: "delighted.", startTime: 0.5, endTime: 0.9)
                ])
            ))
        ])

        XCTAssertFalse(unattributed.volatileHasAttributedSpeaker)
        XCTAssertEqual(unattributed.volatileDisplayText, "[?] delighted.")
        XCTAssertEqual(unattributed.volatileLiveBubbleText, "delighted.")
        XCTAssertEqual(unattributed.liveFooterDisplayText, "delighted.")

        let attributed = LiveTranscriptDebugSnapshot(events: [
            .snapshot(StreamingTranscriptSnapshot(
                stable: Transcript(),
                volatile: Transcript(segments: [
                    TranscriptSegment(text: "delighted.", startTime: 0.5, endTime: 0.9, speaker: SpeakerID(rawValue: "speaker_1"))
                ])
            ))
        ])

        XCTAssertTrue(attributed.volatileHasAttributedSpeaker)
        XCTAssertEqual(attributed.volatileLiveBubbleText, "[Speaker 1] delighted.")
        XCTAssertEqual(attributed.liveFooterDisplayText, "[Speaker 1] delighted.")
    }

    @MainActor
    func testAudioInputMonitorStoreQuantizesLevelAndTracksSilence() {
        let store = AudioInputMonitorStore(
            monitor: AudioInputSilenceMonitor(silenceDurationThreshold: 2.0)
        )
        XCTAssertEqual(store.displayLevel, 0)
        XCTAssertFalse(store.hasReceivedLevel)
        XCTAssertFalse(store.isSustainedSilence)

        store.record(AudioLevel(rms: 0, peak: 0, time: 0.0))
        XCTAssertTrue(store.hasReceivedLevel)
        XCTAssertFalse(store.isSustainedSilence)

        store.record(AudioLevel(rms: 0, peak: 0, time: 2.5))
        XCTAssertTrue(store.isSustainedSilence)
        XCTAssertEqual(store.silentSeconds, 2)

        store.record(AudioLevel(rms: 0.2, peak: 0.99, time: 2.6))
        XCTAssertFalse(store.isSustainedSilence)
        XCTAssertEqual(store.silentSeconds, 0)
        XCTAssertTrue(store.isClipping)
        XCTAssertGreaterThan(store.displayLevel, 0.5)

        store.reset()
        XCTAssertFalse(store.hasReceivedLevel)
        XCTAssertEqual(store.displayLevel, 0)
        XCTAssertFalse(store.isClipping)
    }

    func testLiveTranscriptTurnBridgesTransientSameSpeakerGapsAndPreservesSpeakerChanges() {
        let speaker0 = SpeakerID(rawValue: "speaker_0")
        let speaker1 = SpeakerID(rawValue: "speaker_1")
        let segments = [
            TranscriptSegment(text: "So you won't mind, but", startTime: 0.0, endTime: 1.5, speaker: speaker0),
            TranscriptSegment(text: "hey!", startTime: 1.5, endTime: 1.8, speaker: nil),
            TranscriptSegment(text: "Back up.", startTime: 1.8, endTime: 2.5, speaker: speaker0),
            TranscriptSegment(text: "um", startTime: 2.5, endTime: 2.8, speaker: nil),
            TranscriptSegment(text: "Non-alcoholic beer.", startTime: 2.8, endTime: 4.0, speaker: speaker1)
        ]

        let turns = LiveTranscriptTurn.turns(from: segments)

        XCTAssertEqual(turns.count, 3)
        XCTAssertEqual(turns[0].speaker, speaker0)
        XCTAssertEqual(turns[0].speakerLabel, "Speaker 0")
        XCTAssertEqual(turns[0].text, "So you won't mind, but hey! Back up.")
        XCTAssertNil(turns[1].speaker)
        XCTAssertEqual(turns[1].text, "um")
        XCTAssertEqual(turns[2].speaker, speaker1)
        XCTAssertEqual(turns[2].speakerLabel, "Speaker 1")
        XCTAssertEqual(turns[2].text, "Non-alcoholic beer.")

        var incremental = LiveTranscriptDebugSnapshot()
        for count in 1...segments.count {
            incremental.apply(StreamingTranscriptSnapshot(stable: Transcript(segments: Array(segments.prefix(count)))))
        }
        XCTAssertEqual(incremental.stableTurns, turns)
    }

    func testLiveTranscriptDebugSnapshotPreservesTranscriptAcrossInputSwitchSessionRestart() {
        let speaker0 = SpeakerID(rawValue: "speaker_0")
        let speaker1 = SpeakerID(rawValue: "speaker_1")

        var snapshot = LiveTranscriptDebugSnapshot()
        snapshot.apply(.progress(TranscriptionProgress(processedDuration: 4.5)))
        snapshot.apply(StreamingTranscriptSnapshot(
            stable: Transcript(segments: [
                TranscriptSegment(text: "Testing microphone speech.", startTime: 0.2, endTime: 2.0, speaker: speaker0)
            ]),
            volatile: Transcript(segments: [
                TranscriptSegment(text: "Switching now", startTime: 2.2, endTime: 3.1, speaker: speaker0)
            ])
        ))

        // Switch input mid-session: prior committed + trailing volatile text should be archived.
        snapshot.beginNewSessionPreservingTranscript()

        XCTAssertEqual(snapshot.stableText, "Testing microphone speech. Switching now")
        XCTAssertEqual(snapshot.volatileText, "")
        XCTAssertEqual(snapshot.stableTurns.count, 1)
        XCTAssertEqual(snapshot.segmentCount, 2)

        // New input starts with empty stable segments and 2s of silence: prior speech must stay visible.
        snapshot.apply(.progress(TranscriptionProgress(processedDuration: 2.0)))
        snapshot.apply(StreamingTranscriptSnapshot(stable: Transcript(segments: []), volatile: nil))

        XCTAssertEqual(snapshot.stableText, "Testing microphone speech. Switching now")
        XCTAssertEqual(snapshot.stableTurns.count, 1)
        XCTAssertEqual(snapshot.processedDuration ?? -1, 6.5, accuracy: 0.001)

        // New speech arrives from the second input: starts a distinct turn with offset timestamps and unique ID.
        snapshot.apply(StreamingTranscriptSnapshot(
            stable: Transcript(segments: [
                TranscriptSegment(text: "Desktop video audio.", startTime: 2.1, endTime: 4.0, speaker: speaker1)
            ]),
            volatile: nil
        ))

        XCTAssertEqual(snapshot.stableText, "Testing microphone speech. Switching now Desktop video audio.")
        XCTAssertEqual(snapshot.segmentCount, 3)
        XCTAssertEqual(snapshot.stableTurns.count, 2)
        XCTAssertNotEqual(snapshot.stableTurns[0].id, snapshot.stableTurns[1].id)
        XCTAssertEqual(snapshot.stableTurns[1].text, "Desktop video audio.")
        XCTAssertEqual(snapshot.stableTurns[1].startTime, 6.6, accuracy: 0.001)
    }

    func testLiveTranscriptTurnAbsorbsLeadingEdgePunctuationAndLiveTrailingUnattributedSegmentsWithoutJumping() {
        let speaker0 = SpeakerID(rawValue: "speaker_0")
        let speaker1 = SpeakerID(rawValue: "speaker_1")
        let segments = [
            TranscriptSegment(text: "All", startTime: 2.0, endTime: 2.1, speaker: nil),
            TranscriptSegment(text: "right, we are transcribing", startTime: 2.1, endTime: 4.0, speaker: speaker0),
            TranscriptSegment(text: "?", startTime: 4.0, endTime: 4.0, speaker: nil),
            TranscriptSegment(text: "Still waiting for diarizer", startTime: 4.2, endTime: 5.5, speaker: nil)
        ]

        let turns = LiveTranscriptTurn.turns(from: segments)
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns[0].speaker, speaker0)
        XCTAssertEqual(turns[0].text, "All right, we are transcribing? Still waiting for diarizer")

        // Incremental streaming arrival must match full rebuilds identically (zero layout bounce).
        var incremental = LiveTranscriptDebugSnapshot()
        for count in 1...segments.count {
            incremental.apply(StreamingTranscriptSnapshot(stable: Transcript(segments: Array(segments.prefix(count)))))
        }
        XCTAssertEqual(incremental.stableTurns, turns)
        XCTAssertEqual(
            incremental.formattedTranscriptText,
            "Speaker 0:\nAll right, we are transcribing? Still waiting for diarizer"
        )

        // When a genuinely different speaker arrives after the unattributed segment, it splits cleanly.
        let withSecondSpeaker = segments + [
            TranscriptSegment(text: "Hello back.", startTime: 5.8, endTime: 6.5, speaker: speaker1)
        ]
        incremental.apply(StreamingTranscriptSnapshot(stable: Transcript(segments: withSecondSpeaker)))
        XCTAssertEqual(incremental.stableTurns, LiveTranscriptTurn.turns(from: withSecondSpeaker))
        XCTAssertEqual(incremental.stableTurns.last?.speaker, speaker1)
        XCTAssertEqual(incremental.stableTurns.last?.text, "Hello back.")
    }

    func testLiveTranscriptDebugSnapshotTruncatesLongVolatileTextAtWordBoundaries() {
        let repeated = Array(repeating: "hacking", count: 120).joined(separator: " ")
        let snapshot = LiveTranscriptDebugSnapshot(events: [
            .snapshot(StreamingTranscriptSnapshot(
                stable: Transcript(),
                volatile: Transcript(segments: [
                    TranscriptSegment(text: repeated, startTime: 0, endTime: 30)
                ])
            ))
        ])

        XCTAssertTrue(snapshot.volatileLiveBubbleText.hasPrefix("... hacking "))
    }

    func testLiveTranscriptTurnAppliesSpeakerIdentityMapCoalescesMergesAndReversesOnUnmerge() {
        let speaker0 = SpeakerID(rawValue: "speaker_0")
        let speaker1 = SpeakerID(rawValue: "speaker_1")
        let speaker2 = SpeakerID(rawValue: "speaker_2")

        let snapshot = LiveTranscriptDebugSnapshot(events: [
            .snapshot(StreamingTranscriptSnapshot(
                stable: Transcript(segments: [
                    TranscriptSegment(text: "Welcome everyone.", startTime: 0, endTime: 2, speaker: speaker0),
                    TranscriptSegment(text: "I'm Michael Che.", startTime: 2, endTime: 4, speaker: speaker1),
                    TranscriptSegment(text: "I'm Colin Jost.", startTime: 4, endTime: 6, speaker: speaker0),
                    TranscriptSegment(text: "And here is tonight's news.", startTime: 6, endTime: 8, speaker: speaker2)
                ]),
                volatile: Transcript(segments: [
                    TranscriptSegment(text: "Live from New York", startTime: 8, endTime: 9, speaker: speaker2)
                ])
            ))
        ])

        XCTAssertEqual(snapshot.stableTurns.count, 4)
        XCTAssertEqual(
            LiveTranscriptTurn.detectedSpeakerIDs(in: snapshot.stableTurns),
            [speaker0, speaker1, speaker2]
        )

        var map = SpeakerIdentityMap()
        map.setDisplayName("Colin Jost", for: speaker0)
        map.setDisplayName("Michael Che", for: speaker1)
        map.merge(speaker2, into: speaker0)

        let mappedTurns = LiveTranscriptTurn.applying(map, to: snapshot.stableTurns)
        XCTAssertEqual(mappedTurns.count, 3)
        XCTAssertEqual(mappedTurns[0].speakerLabel, "Colin Jost")
        XCTAssertEqual(mappedTurns[1].speakerLabel, "Michael Che")
        XCTAssertEqual(mappedTurns[2].speaker, speaker0)
        XCTAssertEqual(mappedTurns[2].speakerLabel, "Colin Jost")
        XCTAssertEqual(mappedTurns[2].text, "I'm Colin Jost. And here is tonight's news.")
        XCTAssertEqual(mappedTurns[2].endTime, 8, accuracy: 0.001)

        XCTAssertEqual(snapshot.volatileLiveBubbleText(applying: map), "[Colin Jost] Live from New York")
        XCTAssertEqual(
            snapshot.formattedTranscriptText(applying: map),
            """
            Colin Jost:
            Welcome everyone.

            Michael Che:
            I'm Michael Che.

            Colin Jost:
            I'm Colin Jost. And here is tonight's news.

            [Colin Jost] Live from New York
            """
        )

        // Unmerging restores the original separate turn without mutating snapshot.
        map.unmerge(speaker2)
        let unmergedTurns = LiveTranscriptTurn.applying(map, to: snapshot.stableTurns)
        XCTAssertEqual(unmergedTurns.count, 4)
        XCTAssertEqual(unmergedTurns[3].speaker, speaker2)
        XCTAssertEqual(unmergedTurns[3].speakerLabel, "Speaker 2")
    }

    func testTranscriptAutoScrollTrackerUnpinsOnUserScrollUpAndResnapsAtBottom() {
        var tracker = TranscriptAutoScrollTracker()
        XCTAssertTrue(tracker.isPinnedToBottom)

        // New text grows content height while already pinned at bottom -> stay pinned so programmatic scroll follows.
        let atBottom = TranscriptAutoScrollTracker.GeometrySnapshot(
            offsetY: 400,
            contentHeight: 900,
            containerHeight: 500
        )
        let afterNewTextBeforeScroll = TranscriptAutoScrollTracker.GeometrySnapshot(
            offsetY: 400,
            contentHeight: 960,
            containerHeight: 500
        )
        tracker.handleGeometryChange(from: atBottom, to: afterNewTextBeforeScroll)
        XCTAssertTrue(tracker.isPinnedToBottom)

        // User scrolls up -> immediately unpins even if content grows on the same frame.
        let scrolledUp = TranscriptAutoScrollTracker.GeometrySnapshot(
            offsetY: 320,
            contentHeight: 980,
            containerHeight: 500
        )
        tracker.handleGeometryChange(from: afterNewTextBeforeScroll, to: scrolledUp)
        XCTAssertFalse(tracker.isPinnedToBottom)

        // More live text arrives while scrolled up -> remains unpinned.
        let moreTextWhileScrolledUp = TranscriptAutoScrollTracker.GeometrySnapshot(
            offsetY: 320,
            contentHeight: 1_060,
            containerHeight: 500
        )
        tracker.handleGeometryChange(from: scrolledUp, to: moreTextWhileScrolledUp)
        XCTAssertFalse(tracker.isPinnedToBottom)

        // User scrolls down close to bottom (within 36pt threshold) -> snaps back to pinned.
        let snappedBack = TranscriptAutoScrollTracker.GeometrySnapshot(
            offsetY: 540,
            contentHeight: 1_060,
            containerHeight: 500
        )
        tracker.handleGeometryChange(from: moreTextWhileScrolledUp, to: snappedBack)
        XCTAssertTrue(tracker.isPinnedToBottom)

        // Banner/drawer appearing above or below shrinks containerHeight while pinned ->
        // must stay pinned and ask caller to re-anchor to bottom instead of unsticking!
        let bannerAppeared = TranscriptAutoScrollTracker.GeometrySnapshot(
            offsetY: 540,
            contentHeight: 1_060,
            containerHeight: 440
        )
        let shouldResnap = tracker.handleGeometryChange(from: snappedBack, to: bannerAppeared)
        XCTAssertTrue(tracker.isPinnedToBottom)
        XCTAssertTrue(shouldResnap)

        // If user is already scrolled up, shrinking containerHeight must NOT force-pin them back down.
        let scrolledUpBeforeBanner = TranscriptAutoScrollTracker.GeometrySnapshot(
            offsetY: 200,
            contentHeight: 1_060,
            containerHeight: 500
        )
        tracker.handleGeometryChange(from: snappedBack, to: scrolledUpBeforeBanner)
        XCTAssertFalse(tracker.isPinnedToBottom)
        let bannerWhileScrolledUp = TranscriptAutoScrollTracker.GeometrySnapshot(
            offsetY: 200,
            contentHeight: 1_060,
            containerHeight: 440
        )
        let resnapWhileScrolledUp = tracker.handleGeometryChange(from: scrolledUpBeforeBanner, to: bannerWhileScrolledUp)
        XCTAssertFalse(tracker.isPinnedToBottom)
        XCTAssertFalse(resnapWhileScrolledUp)

        // Clicking "Jump to bottom" animates offsetY downward across intermediate frames ->
        // must stay pinned mid-animation rather than flickering back to unpinned.
        tracker.snapToBottom()
        let midJumpToBottom = TranscriptAutoScrollTracker.GeometrySnapshot(
            offsetY: 360,
            contentHeight: 1_060,
            containerHeight: 440
        )
        let resnapMidJump = tracker.handleGeometryChange(from: bannerWhileScrolledUp, to: midJumpToBottom)
        XCTAssertTrue(tracker.isPinnedToBottom)
        XCTAssertFalse(resnapMidJump)
    }
}
