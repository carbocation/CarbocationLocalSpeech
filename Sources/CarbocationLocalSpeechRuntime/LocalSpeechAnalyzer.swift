import CarbocationFluidAudioASRRuntime
import CarbocationLocalSpeech
import Foundation

public actor LocalSpeechAnalyzer: Sendable {
    private let transcriber: any SpeechTranscriber
    private let diarizer: (any SpeakerDiarizer)?
    private let streamingDiarizer: (any StreamingSpeakerDiarizer)?

    public init(
        transcriber: any SpeechTranscriber,
        diarizer: (any SpeakerDiarizer)? = nil,
        streamingDiarizer: (any StreamingSpeakerDiarizer)? = nil
    ) {
        self.transcriber = transcriber
        self.diarizer = diarizer
        self.streamingDiarizer = streamingDiarizer
    }

    public func analyze(file url: URL, options: SpeechAnalysisOptions) async throws -> SpeechAnalysisResult {
        try options.diarization?.options.validate()
        guard options.diarization == nil || diarizer != nil else {
            throw SpeechAnalysisError.unsupportedFeature(
                "Diarization was requested, but no speaker diarizer is registered."
            )
        }

        let activeTranscriber = transcriber
        let activeDiarizer = diarizer
        let transcriptionOptions = await resolvedTranscriptionOptionsForDiarization(
            options.transcription,
            policy: options.diarization?.policy,
            transcriber: activeTranscriber
        )

        return try await withThrowingTaskGroup(of: SpeechAnalysisSubResult.self) { group in
            group.addTask {
                let transcript = try await activeTranscriber.transcribe(
                    file: url,
                    options: transcriptionOptions
                )
                return .transcript(transcript)
            }

            if let diarizationRequest = options.diarization,
               let registeredDiarizer = activeDiarizer {
                group.addTask {
                    let diarization = try await registeredDiarizer.diarize(
                        file: url,
                        options: diarizationRequest.options
                    )
                    return .diarization(diarization)
                }
            }

            var transcript: Transcript?
            var diarization: DiarizationResult?

            while let subResult = try await group.next() {
                switch subResult {
                case .transcript(let value):
                    transcript = value
                case .diarization(let value):
                    diarization = value
                }
            }

            return makeSpeechAnalysisResult(
                transcript: transcript,
                diarization: diarization,
                diarizationRequest: options.diarization
            )
        }
    }

    public func analyze(audio: PreparedAudio, options: SpeechAnalysisOptions) async throws -> SpeechAnalysisResult {
        try options.diarization?.options.validate()
        guard options.diarization == nil || diarizer != nil else {
            throw SpeechAnalysisError.unsupportedFeature(
                "Diarization was requested, but no speaker diarizer is registered."
            )
        }

        let activeTranscriber = transcriber
        let activeDiarizer = diarizer
        let transcriptionOptions = await resolvedTranscriptionOptionsForDiarization(
            options.transcription,
            policy: options.diarization?.policy,
            transcriber: activeTranscriber
        )

        return try await withThrowingTaskGroup(of: SpeechAnalysisSubResult.self) { group in
            group.addTask {
                let transcript = try await activeTranscriber.transcribe(
                    audio: audio,
                    options: transcriptionOptions
                )
                return .transcript(transcript)
            }

            if let diarizationRequest = options.diarization,
               let registeredDiarizer = activeDiarizer {
                group.addTask {
                    let diarization = try await registeredDiarizer.diarize(
                        audio: audio,
                        options: diarizationRequest.options
                    )
                    return .diarization(diarization)
                }
            }

            var transcript: Transcript?
            var diarization: DiarizationResult?

            while let subResult = try await group.next() {
                switch subResult {
                case .transcript(let value):
                    transcript = value
                case .diarization(let value):
                    diarization = value
                }
            }

            return makeSpeechAnalysisResult(
                transcript: transcript,
                diarization: diarization,
                diarizationRequest: options.diarization
            )
        }
    }

    public nonisolated func stream(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        options: StreamingSpeechAnalysisOptions
    ) -> AsyncThrowingStream<StreamingSpeechAnalysisEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try options.diarization?.options.validate()
                    guard options.diarization == nil || streamingDiarizer != nil else {
                        throw SpeechAnalysisError.unsupportedFeature(
                            "Streaming diarization was requested, but no streaming speaker diarizer is registered."
                        )
                    }

                    if let diarizationRequest = options.diarization,
                       let activeStreamingDiarizer = streamingDiarizer {
                        try await streamWithDiarization(
                            audio: audio,
                            options: options,
                            diarizationRequest: diarizationRequest,
                            transcriber: transcriber,
                            streamingDiarizer: activeStreamingDiarizer,
                            continuation: continuation
                        )
                    } else {
                        try await streamTranscriptionOnly(
                            audio: audio,
                            options: options,
                            transcriber: transcriber,
                            continuation: continuation
                        )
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

private enum SpeechAnalysisSubResult: Sendable {
    case transcript(Transcript)
    case diarization(DiarizationResult)
}

/// Automatically requests word timestamps when word-level speaker attribution is
/// active and the loaded transcriber advertises word-timestamp support, so
/// `SpeakerAttributionMerger` can split segments cleanly on speaker-change words.
internal func resolvedTranscriptionOptionsForDiarization(
    _ options: TranscriptionOptions,
    policy: SpeakerAttributionPolicy?,
    transcriber: any SpeechTranscriber
) async -> TranscriptionOptions {
    guard let policy,
          policy != .segmentLargestOverlap,
          options.timestampMode == .segments
    else {
        return options
    }

    let supportsWordTimestamps: Bool
    if let engine = transcriber as? LocalSpeechEngine {
        supportsWordTimestamps = await engine.currentLoadedModelInfo()?.capabilities.supportsWordTimestamps == true
    } else if let fluidEngine = transcriber as? FluidAudioASREngine {
        supportsWordTimestamps = await fluidEngine.currentModelInfo()?.capabilities.supportsWordTimestamps == true
    } else {
        supportsWordTimestamps = false
    }

    guard supportsWordTimestamps else {
        return options
    }

    var updated = options
    updated.timestampMode = .words
    return updated
}

private func makeSpeechAnalysisResult(
    transcript: Transcript?,
    diarization: DiarizationResult?,
    diarizationRequest: DiarizationRequest?
) -> SpeechAnalysisResult {
    var attributedResult: SpeakerAttributionMergeResult?
    if let transcript,
       let diarization,
       let diarizationRequest {
        attributedResult = SpeakerAttributionMerger.merge(
            transcript: transcript,
            diarization: diarization,
            policy: diarizationRequest.policy,
            timingOptions: diarizationRequest.attributionTimingOptions
        )
    }

    let diagnostics = (transcript?.backend != nil
        ? [SpeechDiagnostic(source: "analyzer", message: "Cooperative ASR finished")]
        : []
    ) + (diarization?.diagnostics ?? []) + (attributedResult?.diagnostics ?? [])

    return SpeechAnalysisResult(
        transcript: transcript,
        diarization: diarization,
        speakerAttributedTranscript: attributedResult?.transcript,
        diagnostics: diagnostics,
        diarizationStatus: diarizationRequest == nil ? .notRequested : .completed
    )
}

private func streamTranscriptionOnly(
    audio: AsyncThrowingStream<AudioChunk, Error>,
    options: StreamingSpeechAnalysisOptions,
    transcriber: any SpeechTranscriber,
    continuation: AsyncThrowingStream<StreamingSpeechAnalysisEvent, Error>.Continuation
) async throws {
    let state = StreamingSpeechAnalysisState(diarizationRequest: nil)
    let transcriptStream = transcriber.stream(audio: audio, options: options.transcription)

    for try await event in transcriptStream {
        try yieldStreamingEvents(await state.recordTranscription(event), to: continuation)
    }

    try yieldStreamingEvent(await state.completed(), to: continuation)
}

private func streamWithDiarization(
    audio: AsyncThrowingStream<AudioChunk, Error>,
    options: StreamingSpeechAnalysisOptions,
    diarizationRequest: StreamingDiarizationRequest,
    transcriber: any SpeechTranscriber,
    streamingDiarizer: any StreamingSpeakerDiarizer,
    continuation: AsyncThrowingStream<StreamingSpeechAnalysisEvent, Error>.Continuation
) async throws {
    let audioBroadcast = AudioStreamBroadcast.makeConsumerPair(
        bufferLimit: options.audioFanOutBufferLimit,
        backlogPolicy: options.backlogPolicy
    )
    let state = StreamingSpeechAnalysisState(diarizationRequest: diarizationRequest)

    do {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    var reportedDroppedConsumers = Set<AudioStreamConsumer>()
                    var broadcastError: Error?
                    var sharedResampler: StreamingAudioResampler?

                    func emitNormalized(_ chunk: AudioChunk) async throws -> Bool {
                        let result: AudioStreamBroadcastResult
                        do {
                            result = try await audioBroadcast.broadcaster.broadcast(chunk)
                        } catch {
                            broadcastError = error
                            throw error
                        }
                        for consumer in result.droppedConsumers where reportedDroppedConsumers.insert(consumer).inserted {
                            if consumer == .diarization {
                                if let diagnostic = await state.recordDiarizationDropped() {
                                    try yieldStreamingEvent(.transcription(.diagnostic(diagnostic)), to: continuation)
                                }
                            } else {
                                try yieldStreamingEvent(.transcription(.diagnostic(SpeechDiagnostic(
                                    source: "analyzer",
                                    message: "Dropped \(consumer.displayName) stream after it exceeded the real-time fan-out buffer limit; transcription will continue."
                                ))), to: continuation)
                            }
                        }
                        return result.hasActiveConsumers
                    }

                    do {
                        for try await chunk in audio {
                            try Task.checkCancellation()
                            let needsSharedNormalization = sharedResampler != nil
                                || abs(chunk.sampleRate - 16_000) > 0.000_1
                                || chunk.channelCount != 1

                            let chunkToBroadcast: AudioChunk
                            if needsSharedNormalization {
                                let resampler = sharedResampler ?? StreamingAudioResampler(
                                    targetSampleRate: 16_000,
                                    targetChannelCount: 1
                                )
                                sharedResampler = resampler
                                let normalized = try resampler.process(chunk)
                                if normalized.samples.isEmpty && normalized.recoveryEvent == nil {
                                    continue
                                }
                                chunkToBroadcast = normalized
                            } else {
                                chunkToBroadcast = chunk
                            }

                            guard try await emitNormalized(chunkToBroadcast) else { break }
                        }
                        if let tail = try sharedResampler?.flush(), !tail.samples.isEmpty {
                            _ = try await emitNormalized(tail)
                        }
                        await audioBroadcast.broadcaster.finish()
                    } catch is CancellationError {
                        await audioBroadcast.broadcaster.finish(throwing: CancellationError())
                        throw CancellationError()
                    } catch {
                        await audioBroadcast.broadcaster.finish(throwing: error)
                        if broadcastError != nil {
                            throw error
                        }
                    }
                }

                group.addTask {
                    var streamingTranscriptionOptions = options.transcription
                    streamingTranscriptionOptions.transcription = await resolvedTranscriptionOptionsForDiarization(
                        options.transcription.transcription,
                        policy: diarizationRequest.attributionPolicy,
                        transcriber: transcriber
                    )
                    let transcriptStream = transcriber.stream(
                        audio: audioBroadcast.asr,
                        options: streamingTranscriptionOptions
                    )
                    for try await event in transcriptStream {
                        try yieldStreamingEvents(await state.recordTranscription(event), to: continuation)
                    }
                }

                group.addTask {
                    do {
                        let diarizationStream = streamingDiarizer.stream(
                            audio: audioBroadcast.diarization,
                            options: diarizationRequest.streamingOptions
                        )
                        for try await snapshot in diarizationStream {
                            if options.backlogPolicy == .dropDiarization,
                               await state.diarizationWasDropped() {
                                return
                            }
                            try Task.checkCancellation()
                            try yieldStreamingEvents(try await state.recordDiarization(snapshot), to: continuation)
                        }
                    } catch is CancellationError {
                        if options.backlogPolicy == .dropDiarization,
                           await state.diarizationWasDropped() {
                            return
                        }
                        throw CancellationError()
                    }
                }

                do {
                    while try await group.next() != nil {}
                } catch {
                    group.cancelAll()
                    await audioBroadcast.broadcaster.finish(throwing: error)
                    throw error
                }
            }
        } onCancel: {
            Task {
                await audioBroadcast.broadcaster.finish(throwing: CancellationError())
            }
        }
    } catch {
        await audioBroadcast.broadcaster.finish(throwing: error)
        throw error
    }

    try yieldStreamingEvent(await state.completed(), to: continuation)
}

private func yieldStreamingEvents(
    _ events: [StreamingSpeechAnalysisEvent],
    to continuation: AsyncThrowingStream<StreamingSpeechAnalysisEvent, Error>.Continuation
) throws {
    for event in events {
        try yieldStreamingEvent(event, to: continuation)
    }
}

private func yieldStreamingEvent(
    _ event: StreamingSpeechAnalysisEvent,
    to continuation: AsyncThrowingStream<StreamingSpeechAnalysisEvent, Error>.Continuation
) throws {
    switch continuation.yield(event) {
    case .enqueued, .dropped:
        return
    case .terminated:
        throw CancellationError()
    @unknown default:
        return
    }
}

private struct AudioStreamBroadcast: Sendable {
    var broadcaster: AudioStreamBroadcaster
    var asr: AsyncThrowingStream<AudioChunk, Error>
    var diarization: AsyncThrowingStream<AudioChunk, Error>

    static func makeConsumerPair(
        bufferLimit: Int,
        backlogPolicy: StreamingAudioBacklogPolicy
    ) -> AudioStreamBroadcast {
        let bufferLimit = max(1, bufferLimit)
        let asrSink = AudioStreamSink.make(bufferLimit: bufferLimit)
        let diarizationSink = AudioStreamSink.make(bufferLimit: bufferLimit)
        let broadcaster = AudioStreamBroadcaster(
            bufferLimit: bufferLimit,
            backlogPolicy: backlogPolicy,
            sinks: [
                AudioStreamBroadcaster.Sink(
                    id: asrSink.id,
                    consumer: .transcription,
                    continuation: asrSink.continuation
                ),
                AudioStreamBroadcaster.Sink(
                    id: diarizationSink.id,
                    consumer: .diarization,
                    continuation: diarizationSink.continuation
                )
            ]
        )

        return AudioStreamBroadcast(
            broadcaster: broadcaster,
            asr: asrSink.stream,
            diarization: diarizationSink.stream
        )
    }
}

private struct AudioStreamSink: Sendable {
    var id: UUID
    var stream: AsyncThrowingStream<AudioChunk, Error>
    var continuation: AsyncThrowingStream<AudioChunk, Error>.Continuation

    static func make(bufferLimit: Int) -> AudioStreamSink {
        let id = UUID()
        var continuation: AsyncThrowingStream<AudioChunk, Error>.Continuation!
        let stream = AsyncThrowingStream<AudioChunk, Error>(
            bufferingPolicy: .bufferingOldest(max(1, bufferLimit))
        ) { newContinuation in
            continuation = newContinuation
        }
        return AudioStreamSink(id: id, stream: stream, continuation: continuation)
    }
}

private enum AudioStreamBroadcastError: Error, LocalizedError, Sendable {
    case consumerBacklogExceeded(consumer: String, bufferLimit: Int)

    var errorDescription: String? {
        switch self {
        case .consumerBacklogExceeded(let consumer, let bufferLimit):
            return "Audio stream consumer '\(consumer)' fell behind the real-time fan-out buffer limit (\(bufferLimit) chunks)."
        }
    }
}

private enum AudioStreamConsumer: String, Sendable {
    case transcription
    case diarization

    var displayName: String { rawValue }
}

private struct AudioStreamBroadcastResult: Sendable {
    var hasActiveConsumers: Bool
    var droppedConsumers: [AudioStreamConsumer]
}

private actor AudioStreamBroadcaster {
    struct Sink: Sendable {
        var id: UUID
        var consumer: AudioStreamConsumer
        var continuation: AsyncThrowingStream<AudioChunk, Error>.Continuation
    }

    private var sinks: [Sink]
    private let bufferLimit: Int
    private let backlogPolicy: StreamingAudioBacklogPolicy
    private var isFinished = false

    init(
        bufferLimit: Int,
        backlogPolicy: StreamingAudioBacklogPolicy,
        sinks: [Sink]
    ) {
        self.sinks = sinks
        self.bufferLimit = max(1, bufferLimit)
        self.backlogPolicy = backlogPolicy
    }

    @discardableResult
    func broadcast(_ chunk: AudioChunk) throws -> AudioStreamBroadcastResult {
        guard !isFinished, !sinks.isEmpty else {
            isFinished = true
            return AudioStreamBroadcastResult(hasActiveConsumers: false, droppedConsumers: [])
        }

        var activeSinks: [Sink] = []
        var droppedConsumers: [AudioStreamConsumer] = []
        for sink in sinks {
            switch sink.continuation.yield(chunk) {
            case .enqueued:
                activeSinks.append(sink)
            case .dropped:
                let error = AudioStreamBroadcastError.consumerBacklogExceeded(
                    consumer: sink.consumer.displayName,
                    bufferLimit: bufferLimit
                )
                if backlogPolicy == .dropDiarization, sink.consumer == .diarization {
                    sink.continuation.finish()
                    droppedConsumers.append(sink.consumer)
                } else {
                    finishLocked(throwing: error)
                    throw error
                }
            case .terminated:
                break
            @unknown default:
                activeSinks.append(sink)
            }
        }

        sinks = activeSinks
        if sinks.isEmpty {
            isFinished = true
            return AudioStreamBroadcastResult(
                hasActiveConsumers: false,
                droppedConsumers: droppedConsumers
            )
        }
        return AudioStreamBroadcastResult(
            hasActiveConsumers: true,
            droppedConsumers: droppedConsumers
        )
    }

    func finish() {
        guard !isFinished else { return }
        finishLocked()
    }

    func finish(throwing error: Error) {
        guard !isFinished else { return }
        finishLocked(throwing: error)
    }

    private func finishLocked(throwing error: Error? = nil) {
        isFinished = true
        let activeSinks = sinks
        sinks.removeAll()
        for sink in activeSinks {
            if let error {
                sink.continuation.finish(throwing: error)
            } else {
                sink.continuation.finish()
            }
        }
    }

}

private actor StreamingSpeechAnalysisState {
    private let diarizationRequest: StreamingDiarizationRequest?
    private var latestTranscriptSnapshot: StreamingTranscriptSnapshot?
    private var latestDiarizationSnapshot: StreamingDiarizationSnapshot?
    private var lastEmittedSpeakerAttributedSnapshot: StreamingTranscriptSnapshot?
    private var finalTranscript: Transcript?
    private var lockedStableAttributions: [UUID: LockedStableAttribution] = [:]
    private var speakerVoiceEmbeddingCache = SpeakerVoiceEmbeddingCache()
    private var diagnostics: [SpeechDiagnostic] = []
    private var diarizationStatus: SpeechAnalysisDiarizationStatus

    init(diarizationRequest: StreamingDiarizationRequest?) {
        self.diarizationRequest = diarizationRequest
        diarizationStatus = diarizationRequest == nil ? .notRequested : .completed
    }

    func recordTranscription(_ event: TranscriptEvent) -> [StreamingSpeechAnalysisEvent] {
        var outputs: [StreamingSpeechAnalysisEvent] = [.transcription(event)]

        switch event {
        case .snapshot(let snapshot):
            latestTranscriptSnapshot = snapshotByRestoringSpeakerAttribution(snapshot)
            if let attributed = speakerAttributedSnapshot() {
                lastEmittedSpeakerAttributedSnapshot = attributed
                outputs.append(.speakerAttributedSnapshot(attributed))
            }
        case .completed(let transcript):
            let restoredTranscript = transcriptByRestoringSpeakerAttribution(transcript)
            finalTranscript = restoredTranscript
            latestTranscriptSnapshot = StreamingTranscriptSnapshot(stable: restoredTranscript)
            if let attributed = speakerAttributedSnapshot() {
                lastEmittedSpeakerAttributedSnapshot = attributed
                outputs.append(.speakerAttributedSnapshot(attributed))
            }
        case .started, .audioLevel, .voiceActivity, .diagnostic, .progress, .stats:
            break
        }

        return outputs
    }

    func recordDiarization(_ snapshot: StreamingDiarizationSnapshot) throws -> [StreamingSpeechAnalysisEvent] {
        guard diarizationStatus != .dropped else { return [] }
        try Task.checkCancellation()

        let retainedSnapshot = try snapshotByRetainingStableDiarization(
            snapshotByReconcilingSpeakerIdentities(snapshot)
        )
        try Task.checkCancellation()
        latestDiarizationSnapshot = retainedSnapshot
        var outputs: [StreamingSpeechAnalysisEvent] = [.diarization(retainedSnapshot)]

        if let attributed = speakerAttributedSnapshot(),
           attributed != lastEmittedSpeakerAttributedSnapshot {
            lastEmittedSpeakerAttributedSnapshot = attributed
            outputs.append(.speakerAttributedSnapshot(attributed))
        }

        return outputs
    }

    func recordDiarizationDropped() -> SpeechDiagnostic? {
        guard diarizationStatus != .dropped else { return nil }
        diarizationStatus = .dropped
        let diagnostic = SpeechDiagnostic(
            source: "analyzer",
            message: "Dropped diarization stream after it exceeded the real-time fan-out buffer limit; transcription will continue.",
            code: .diarizationDropped
        )
        diagnostics.append(diagnostic)
        return diagnostic
    }

    func diarizationWasDropped() -> Bool {
        diarizationStatus == .dropped
    }

    func completed() -> StreamingSpeechAnalysisEvent {
        let transcript = finalTranscript ?? latestTranscriptSnapshot?.transcript
        let diarization = diarizationStatus == .dropped ? nil : latestDiarizationSnapshot?.diarization
        let attributed = speakerAttributedTranscript(transcript: transcript, diarization: diarization)
        let diagnostics = diagnostics + (diarization?.diagnostics ?? []) + (attributed?.diagnostics ?? [])

        return .completed(SpeechAnalysisResult(
            transcript: transcript,
            diarization: diarization,
            speakerAttributedTranscript: attributed?.transcript,
            diagnostics: diagnostics,
            diarizationStatus: diarizationStatus
        ))
    }

    private func speakerAttributedSnapshot() -> StreamingTranscriptSnapshot? {
        guard let diarizationRequest,
              let transcriptSnapshot = latestTranscriptSnapshot,
              let diarizationSnapshot = latestDiarizationSnapshot
        else {
            return nil
        }

        let diarization = diarizationSnapshot.diarization
        if diarization.turns.isEmpty {
            // If old diarization turns were pruned during a long pause, keep emitting the
            // restored attributed snapshot so UI consumers never stall or lose speaker turns.
            guard lastEmittedSpeakerAttributedSnapshot != nil else { return nil }
            return transcriptSnapshot
        }
        guard let horizon = attributionHorizon(
            transcriptSnapshot: transcriptSnapshot,
            diarizationSnapshot: diarizationSnapshot,
            request: diarizationRequest
        ) else {
            guard lastEmittedSpeakerAttributedSnapshot != nil else { return nil }
            return transcriptSnapshot
        }

        let windowStart = liveWindowStart(
            transcriptSnapshot: transcriptSnapshot,
            diarizationSnapshot: diarizationSnapshot,
            horizon: horizon,
            request: diarizationRequest
        )
        reconcileLockedSegments(with: transcriptSnapshot.stable.segments)
        refreshLockedStableAttributions(
            diarization: diarization,
            horizon: horizon,
            request: diarizationRequest
        )
        if let lockBefore = lockBefore(
            transcriptSnapshot: transcriptSnapshot,
            diarizationSnapshot: diarizationSnapshot,
            windowStart: windowStart,
            request: diarizationRequest
        ) {
            lockStableSegments(
                before: lockBefore,
                from: transcriptSnapshot.stable,
                diarization: diarization,
                request: diarizationRequest
            )
        }

        let stable = attributedStableTranscript(
            from: transcriptSnapshot.stable,
            diarization: diarization,
            request: diarizationRequest,
            horizon: horizon,
            windowStart: windowStart
        )
        latestTranscriptSnapshot?.stable = stable
        let pruneBefore = lockedAttributionPruneBefore(horizon: horizon, request: diarizationRequest)
        pruneLockedStableAttributions(before: pruneBefore)
        pruneRetainedDiarization(before: pruneBefore)

        let volatile = transcriptSnapshot.volatile.map { transcript in
            attributedTranscript(
                from: transcript,
                segments: transcript.segments,
                diarization: diarization,
                request: diarizationRequest,
                horizon: horizon
            )
        }

        return StreamingTranscriptSnapshot(
            stable: stable,
            volatile: volatile,
            volatileRange: transcriptSnapshot.volatileRange
        )
    }

    private func speakerAttributedTranscript(
        transcript: Transcript?,
        diarization: DiarizationResult?
    ) -> SpeakerAttributionMergeResult? {
        guard let diarizationRequest,
              let transcript,
              let diarization,
              !diarization.turns.isEmpty
        else {
            return nil
        }

        return SpeakerAttributionMerger.merge(
            transcript: transcript,
            diarization: diarization,
            policy: diarizationRequest.attributionPolicy,
            timingOptions: diarizationRequest.attributionTimingOptions
        )
    }

    private func attributedStableTranscript(
        from transcript: Transcript,
        diarization: DiarizationResult,
        request: StreamingDiarizationRequest,
        horizon: TimeInterval,
        windowStart: TimeInterval
    ) -> Transcript {
        let unlockedSegments = transcript.segments.filter { lockedStableAttributions[$0.id] == nil }
        let liveSegments = unlockedSegments.filter {
            segmentOverlaps($0, start: windowStart, end: horizon)
        }
        let liveSegmentIDs = Set(liveSegments.map(\.id))
        let passthroughSegments = unlockedSegments.filter { segment in
            !liveSegmentIDs.contains(segment.id)
        }
        let attributedLive = attributedTranscript(
            from: transcript,
            segments: liveSegments,
            diarization: diarization,
            request: request,
            horizon: horizon
        )
        let lockedSegments = lockedStableAttributions.values
            .flatMap(\.attributedSegments)

        return Transcript(
            segments: (lockedSegments + attributedLive.segments + passthroughSegments).sorted(by: transcriptSegmentOrder),
            language: transcript.language,
            duration: transcript.duration,
            backend: transcript.backend
        )
    }

    private func attributedTranscript(
        from transcript: Transcript,
        segments: [TranscriptSegment],
        diarization: DiarizationResult,
        request: StreamingDiarizationRequest,
        horizon: TimeInterval
    ) -> Transcript {
        var output: [TranscriptSegment] = []
        var pendingMerge: [TranscriptSegment] = []

        func flushPendingMerge() {
            guard !pendingMerge.isEmpty else { return }
            let relevantDiarization = windowedDiarization(diarization, for: pendingMerge)
            let partialTranscript = Transcript(
                segments: pendingMerge,
                language: transcript.language,
                duration: transcript.duration,
                backend: transcript.backend
            )
            let merged = SpeakerAttributionMerger.merge(
                transcript: partialTranscript,
                diarization: relevantDiarization,
                policy: request.attributionPolicy,
                timingOptions: request.attributionTimingOptions
            ).transcript
            output.append(contentsOf: segmentsByRestoringSingleSegmentIdentities(
                merged.segments,
                sources: pendingMerge
            ))
            pendingMerge.removeAll(keepingCapacity: true)
        }

        for segment in segments.sorted(by: transcriptSegmentOrder) {
            if segment.endTime <= horizon {
                pendingMerge.append(segment)
            } else {
                flushPendingMerge()
                output.append(segment)
            }
        }
        flushPendingMerge()

        return Transcript(
            segments: output,
            language: transcript.language,
            duration: transcript.duration,
            backend: transcript.backend
        )
    }

    private func reconcileLockedSegments(with stableSegments: [TranscriptSegment]) {
        let currentFingerprints = segmentFingerprintsByID(stableSegments)

        let staleSegmentIDs = lockedStableAttributions.compactMap { segmentID, lockedAttribution in
            currentFingerprints[segmentID]?.contains(lockedAttribution.sourceFingerprint) == true
                ? nil
                : segmentID
        }
        for segmentID in staleSegmentIDs {
            lockedStableAttributions.removeValue(forKey: segmentID)
        }
    }

    private func segmentFingerprintsByID(
        _ segments: [TranscriptSegment]
    ) -> [UUID: Set<TranscriptSegmentFingerprint>] {
        segments.reduce(into: [UUID: Set<TranscriptSegmentFingerprint>]()) { result, segment in
            result[segment.id, default: []].insert(TranscriptSegmentFingerprint(segment: segment))
        }
    }

    private func pruneLockedStableAttributions(before pruneBefore: TimeInterval?) {
        guard let pruneBefore else { return }
        let prunedSegmentIDs = lockedStableAttributions.compactMap { segmentID, lockedAttribution in
            lockedAttribution.sourceFingerprint.endTime <= pruneBefore ? segmentID : nil
        }
        for segmentID in prunedSegmentIDs {
            lockedStableAttributions.removeValue(forKey: segmentID)
        }
    }

    private func pruneRetainedDiarization(before pruneBefore: TimeInterval?) {
        guard let pruneBefore,
              let snapshot = latestDiarizationSnapshot
        else {
            return
        }

        latestDiarizationSnapshot = StreamingDiarizationSnapshot(
            stable: prunedDiarization(snapshot.stable, before: pruneBefore),
            volatile: snapshot.volatile,
            volatileRange: snapshot.volatileRange
        )
    }

    private func refreshLockedStableAttributions(
        diarization: DiarizationResult,
        horizon: TimeInterval,
        request: StreamingDiarizationRequest
    ) {
        let correctionWindow = max(0, request.lockedAttributionCorrectionWindow)
        guard correctionWindow > 0 else { return }

        let correctionStart = max(0, horizon - correctionWindow)
        let refreshIDs = lockedStableAttributions.compactMap { segmentID, lockedAttribution in
            lockedAttribution.sourceFingerprint.endTime >= correctionStart ? segmentID : nil
        }

        for segmentID in refreshIDs {
            guard var lockedAttribution = lockedStableAttributions[segmentID] else { continue }
            let currentFingerprint = DiarizationEvidenceFingerprint(
                diarization: diarization,
                segment: lockedAttribution.sourceSegment
            )
            guard currentFingerprint != lockedAttribution.diarizationFingerprint else { continue }

            let attributedSegments = attributedSegmentsForLocking(
                sourceSegment: lockedAttribution.sourceSegment,
                diarization: diarization,
                request: request
            )
            lockedAttribution.diarizationFingerprint = currentFingerprint
            lockedAttribution.attributedSegments = attributedSegments.isEmpty
                ? [lockedAttribution.sourceSegment]
                : attributedSegments
            lockedStableAttributions[segmentID] = lockedAttribution
        }
    }

    private func lockStableSegments(
        before lockBefore: TimeInterval,
        from transcript: Transcript,
        diarization: DiarizationResult,
        request: StreamingDiarizationRequest
    ) {
        let candidates = transcript.segments
            .filter {
                $0.endTime <= lockBefore
                    && lockedStableAttributions[$0.id] == nil
                    && !hasSpeakerAttribution($0)
            }
            .sorted(by: transcriptSegmentOrder)
        guard !candidates.isEmpty else { return }

        let relevantDiarization = windowedDiarization(diarization, for: candidates)
        let partialTranscript = Transcript(
            segments: candidates,
            language: transcript.language,
            duration: transcript.duration,
            backend: transcript.backend
        )
        let attributed = SpeakerAttributionMerger.merge(
            transcript: partialTranscript,
            diarization: relevantDiarization,
            policy: request.attributionPolicy,
            timingOptions: request.attributionTimingOptions
        ).transcript
        let attributedSegmentsWithSourceIDs = segmentsByRestoringSingleSegmentIdentities(
            attributed.segments,
            sources: candidates
        )

        for candidate in candidates {
            let attributedSegments = attributedSegmentsWithSourceIDs.filter {
                segmentOverlaps($0, source: candidate)
            }
            guard attributedSegments.contains(where: hasSpeakerAttribution) else {
                continue
            }
            lockedStableAttributions[candidate.id] = LockedStableAttribution(
                sourceSegment: candidate,
                sourceFingerprint: TranscriptSegmentFingerprint(segment: candidate),
                diarizationFingerprint: DiarizationEvidenceFingerprint(
                    diarization: diarization,
                    segment: candidate
                ),
                attributedSegments: attributedSegments
            )
        }
    }

    private func attributedSegmentsForLocking(
        sourceSegment: TranscriptSegment,
        diarization: DiarizationResult,
        request: StreamingDiarizationRequest
    ) -> [TranscriptSegment] {
        let relevantDiarization = windowedDiarization(diarization, for: [sourceSegment])
        let partialTranscript = Transcript(segments: [sourceSegment])
        let attributed = SpeakerAttributionMerger.merge(
            transcript: partialTranscript,
            diarization: relevantDiarization,
            policy: request.attributionPolicy,
            timingOptions: request.attributionTimingOptions
        ).transcript
        return segmentsByRestoringSingleSegmentIdentities(
            attributed.segments,
            sources: [sourceSegment]
        )
    }

    private func attributionHorizon(
        transcriptSnapshot: StreamingTranscriptSnapshot,
        diarizationSnapshot: StreamingDiarizationSnapshot,
        request: StreamingDiarizationRequest
    ) -> TimeInterval? {
        guard let transcriptEnd = latestEnd(transcriptSnapshot),
              let diarizationEnd = latestEnd(diarizationSnapshot)
        else {
            return nil
        }

        let syncedEnd = min(transcriptEnd, diarizationEnd)
        let horizon = syncedEnd - effectiveJitterBufferDelay(request: request, syncedEnd: syncedEnd)
        return horizon >= 0 ? horizon : nil
    }

    private func liveWindowStart(
        transcriptSnapshot: StreamingTranscriptSnapshot,
        diarizationSnapshot: StreamingDiarizationSnapshot,
        horizon: TimeInterval,
        request: StreamingDiarizationRequest
    ) -> TimeInterval {
        let lookbackWindow = max(0, request.attributionLookbackWindow)
        let volatileStarts = [
            transcriptSnapshot.volatileRange?.startTime,
            diarizationSnapshot.volatileRange?.startTime
        ].compactMap { $0 }
        let anchor = volatileStarts.min().map { min($0, horizon) } ?? horizon
        return max(0, anchor - lookbackWindow)
    }

    private func lockBefore(
        transcriptSnapshot: StreamingTranscriptSnapshot,
        diarizationSnapshot: StreamingDiarizationSnapshot,
        windowStart: TimeInterval,
        request: StreamingDiarizationRequest
    ) -> TimeInterval? {
        guard let stableTranscriptEnd = latestEnd(transcriptSnapshot.stable),
              let stableDiarizationEnd = latestEnd(diarizationSnapshot.stable)
        else {
            return nil
        }

        let stableSyncedEnd = min(stableTranscriptEnd, stableDiarizationEnd)
        let stableSyncHorizon = stableSyncedEnd - effectiveJitterBufferDelay(
            request: request,
            syncedEnd: stableSyncedEnd
        )
        guard stableSyncHorizon > 0 else { return nil }
        return min(windowStart, stableSyncHorizon)
    }

    private func effectiveJitterBufferDelay(
        request: StreamingDiarizationRequest,
        syncedEnd: TimeInterval
    ) -> TimeInterval {
        let requestedDelay = max(0, request.attributionJitterBufferDelay)
        let configuredMaximum = request.maximumAttributionJitterBufferDelay.map { max(0, $0) } ?? requestedDelay
        let streamRelativeMaximum = max(0, syncedEnd / 2)
        return min(requestedDelay, configuredMaximum, streamRelativeMaximum)
    }

    private func lockedAttributionPruneBefore(
        horizon: TimeInterval,
        request: StreamingDiarizationRequest
    ) -> TimeInterval? {
        let retainedWindow = max(
            0,
            max(request.attributionLookbackWindow, request.attributionCacheRetentionWindow)
        )
        let pruneBefore = horizon - retainedWindow
        return pruneBefore > 0 ? pruneBefore : nil
    }

    private func windowedDiarization(
        _ diarization: DiarizationResult,
        for segments: [TranscriptSegment]
    ) -> DiarizationResult {
        guard let start = segments.map(\.startTime).min(),
              let end = segments.map(\.endTime).max()
        else {
            return DiarizationResult(
                turns: [],
                speakers: [],
                speakerVoiceEmbeddings: [],
                duration: 0,
                backend: diarization.backend,
                diagnostics: diarization.diagnostics
            )
        }

        let padding: TimeInterval = 0.25
        return windowedDiarization(
            diarization,
            start: max(0, start - padding),
            end: end + padding
        )
    }

    private func windowedDiarization(
        _ diarization: DiarizationResult,
        start: TimeInterval,
        end: TimeInterval
    ) -> DiarizationResult {
        let turns = diarization.turns.filter { overlaps($0, start: start, end: end) }
        let exclusiveTurns = diarization.exclusiveTurns.filter { overlaps($0, start: start, end: end) }
        let orderedSpeakerIDs = (turns + exclusiveTurns).reduce(into: [SpeakerID]()) { ids, turn in
            guard !ids.contains(turn.speaker) else { return }
            ids.append(turn.speaker)
        }
        var speakers = diarization.speakers.filter { orderedSpeakerIDs.contains($0.id) }
        for speakerID in orderedSpeakerIDs where !speakers.contains(where: { $0.id == speakerID }) {
            speakers.append(Speaker(id: speakerID))
        }
        let speakerVoiceEmbeddings = orderedSpeakerIDs.compactMap { speakerID in
            diarization.speakerVoiceEmbeddings.last { $0.speaker == speakerID }
        }

        return DiarizationResult(
            turns: turns,
            exclusiveTurns: exclusiveTurns,
            speakers: speakers,
            speakerVoiceEmbeddings: speakerVoiceEmbeddings,
            duration: max(turns.map(\.endTime).max() ?? 0, exclusiveTurns.map(\.endTime).max() ?? 0),
            backend: diarization.backend,
            diagnostics: diarization.diagnostics
        )
    }

    private func overlaps(_ turn: SpeakerTurn, start: TimeInterval, end: TimeInterval) -> Bool {
        turn.startTime < end && start < turn.endTime
    }

    private func segmentOverlaps(_ segment: TranscriptSegment, start: TimeInterval, end: TimeInterval) -> Bool {
        segment.startTime < end && start < segment.endTime
    }

    private func segmentOverlaps(_ attributed: TranscriptSegment, source: TranscriptSegment) -> Bool {
        attributed.startTime < source.endTime && source.startTime < attributed.endTime
    }

    private func segmentsByRestoringSingleSegmentIdentities(
        _ attributedSegments: [TranscriptSegment],
        sources: [TranscriptSegment]
    ) -> [TranscriptSegment] {
        var restored = attributedSegments
        for source in sources {
            let matchingIndices = restored.indices.filter { index in
                segmentOverlaps(restored[index], source: source)
            }
            guard matchingIndices.count == 1,
                  let index = matchingIndices.first
            else {
                continue
            }
            restored[index].id = source.id
        }
        return restored
    }

    private func hasSpeakerAttribution(_ segment: TranscriptSegment) -> Bool {
        segment.speaker != nil || segment.words.contains { $0.speaker != nil }
    }

    private func snapshotByReconcilingSpeakerIdentities(
        _ snapshot: StreamingDiarizationSnapshot
    ) -> StreamingDiarizationSnapshot {
        guard let diarizationRequest else {
            return snapshot
        }

        var aliases = diarizationRequest.speakerIdentityReconciliation.aliases
        if let matchingOptions = diarizationRequest.speakerIdentityReconciliation.voiceEmbeddingMatching {
            let profiles = snapshot.stable.speakerVoiceEmbeddings + (snapshot.volatile?.speakerVoiceEmbeddings ?? [])
            let result = speakerVoiceEmbeddingCache.reconcile(
                profiles: profiles,
                existingAliases: aliases,
                options: matchingOptions
            )
            aliases = result.reconciliation.aliases
        }

        guard !aliases.isEmpty else {
            return snapshot
        }

        return StreamingDiarizationSnapshot(
            stable: diarizationByReconcilingSpeakerIdentities(snapshot.stable, aliases: aliases),
            volatile: snapshot.volatile.map {
                diarizationByReconcilingSpeakerIdentities($0, aliases: aliases)
            },
            volatileRange: snapshot.volatileRange
        )
    }

    private func diarizationByReconcilingSpeakerIdentities(
        _ diarization: DiarizationResult,
        aliases: [String: String]
    ) -> DiarizationResult {
        let turns = diarization.turns.map { turn in
            turnByReconcilingSpeakerIdentity(turn, aliases: aliases)
        }
        let exclusiveTurns = diarization.exclusiveTurns.map { turn in
            turnByReconcilingSpeakerIdentity(turn, aliases: aliases)
        }
        let speakerByID = diarization.speakers.reduce(into: [SpeakerID: Speaker]()) { speakers, speaker in
            let canonicalID = canonicalSpeakerID(for: speaker.id, aliases: aliases)
            var updatedSpeaker = speaker
            updatedSpeaker.id = canonicalID
            if speakers[canonicalID] == nil || speaker.id == canonicalID {
                speakers[canonicalID] = updatedSpeaker
            }
        }
        let orderedSpeakerIDs = (turns + exclusiveTurns).reduce(into: [SpeakerID]()) { ids, turn in
            guard !ids.contains(turn.speaker) else { return }
            ids.append(turn.speaker)
        }
        let speakers = orderedSpeakerIDs.map { speakerByID[$0] ?? Speaker(id: $0) }
        let speakerVoiceEmbeddings = mergedSpeakerVoiceEmbeddings(
            diarization.speakerVoiceEmbeddings.map { embedding in
                embedding.replacingSpeaker(canonicalSpeakerID(for: embedding.speaker, aliases: aliases))
            },
            orderedSpeakerIDs: orderedSpeakerIDs
        )

        return DiarizationResult(
            turns: turns,
            exclusiveTurns: exclusiveTurns,
            speakers: speakers,
            speakerVoiceEmbeddings: speakerVoiceEmbeddings,
            duration: diarization.duration,
            backend: diarization.backend,
            diagnostics: diarization.diagnostics
        )
    }

    private func turnByReconcilingSpeakerIdentity(
        _ turn: SpeakerTurn,
        aliases: [String: String]
    ) -> SpeakerTurn {
        var updatedTurn = turn
        updatedTurn.speaker = canonicalSpeakerID(for: turn.speaker, aliases: aliases)
        return updatedTurn
    }

    private func canonicalSpeakerID(for speakerID: SpeakerID, aliases: [String: String]) -> SpeakerID {
        let original = speakerID.rawValue
        var current = original
        var visited = Set<String>()

        while let next = aliases[current] {
            guard !visited.contains(next) else {
                return SpeakerID(rawValue: original)
            }
            visited.insert(current)
            current = next
        }

        return SpeakerID(rawValue: current)
    }

    private func snapshotByRetainingStableDiarization(
        _ snapshot: StreamingDiarizationSnapshot
    ) throws -> StreamingDiarizationSnapshot {
        StreamingDiarizationSnapshot(
            stable: try mergedDiarization(previous: latestDiarizationSnapshot?.stable, current: snapshot.stable),
            volatile: snapshot.volatile,
            volatileRange: snapshot.volatileRange
        )
    }

    private func mergedDiarization(
        previous: DiarizationResult?,
        current: DiarizationResult
    ) throws -> DiarizationResult {
        guard let previous else { return current }

        try Task.checkCancellation()
        let turns = try mergedTurns(previous.turns, current.turns)
        let exclusiveTurns = try mergedTurns(previous.exclusiveTurns, current.exclusiveTurns)
        let orderedSpeakerIDs = (turns + exclusiveTurns).reduce(into: [SpeakerID]()) { ids, turn in
            guard !ids.contains(turn.speaker) else { return }
            ids.append(turn.speaker)
        }
        let speakersByID = Dictionary(
            (previous.speakers + current.speakers).map { ($0.id, $0) },
            uniquingKeysWith: { _, current in current }
        )
        let speakers = orderedSpeakerIDs.map { speakersByID[$0] ?? Speaker(id: $0) }
        let speakerVoiceEmbeddings = mergedSpeakerVoiceEmbeddings(
            previous.speakerVoiceEmbeddings + current.speakerVoiceEmbeddings,
            orderedSpeakerIDs: orderedSpeakerIDs
        )

        return DiarizationResult(
            turns: turns,
            exclusiveTurns: exclusiveTurns,
            speakers: speakers,
            speakerVoiceEmbeddings: speakerVoiceEmbeddings,
            duration: max(previous.duration, current.duration),
            backend: current.backend ?? previous.backend,
            diagnostics: current.diagnostics
        )
    }

    private func mergedTurns(_ previous: [SpeakerTurn], _ current: [SpeakerTurn]) throws -> [SpeakerTurn] {
        var output: [SpeakerTurn] = []
        output.reserveCapacity(previous.count + current.count)
        var fingerprints = Set<SpeakerTurnFingerprint>()
        fingerprints.reserveCapacity(previous.count + current.count)

        for turn in previous {
            try Task.checkCancellation()
            let fingerprint = SpeakerTurnFingerprint(turn: turn)
            if fingerprints.insert(fingerprint).inserted {
                output.append(turn)
            }
        }

        for turn in current {
            try Task.checkCancellation()
            var removedFingerprints: [SpeakerTurnFingerprint] = []
            output.removeAll { previousTurn in
                let shouldRemove = shouldSupersedePreviousTurn(previousTurn, with: turn)
                if shouldRemove {
                    removedFingerprints.append(SpeakerTurnFingerprint(turn: previousTurn))
                }
                return shouldRemove
            }
            for fingerprint in removedFingerprints {
                fingerprints.remove(fingerprint)
            }
            let fingerprint = SpeakerTurnFingerprint(turn: turn)
            if fingerprints.insert(fingerprint).inserted {
                output.append(turn)
            }
        }
        return output.sorted { lhs, rhs in
            if lhs.startTime == rhs.startTime {
                return lhs.endTime < rhs.endTime
            }
            return lhs.startTime < rhs.startTime
        }
    }

    private func shouldSupersedePreviousTurn(_ previous: SpeakerTurn, with current: SpeakerTurn) -> Bool {
        guard !previous.isOverlap,
              !current.isOverlap,
              previous.isExclusive == current.isExclusive
        else {
            return false
        }

        let overlap = max(0, min(previous.endTime, current.endTime) - max(previous.startTime, current.startTime))
        guard overlap > 0 else { return false }

        let previousDuration = max(previous.endTime - previous.startTime, .ulpOfOne)
        let currentDuration = max(current.endTime - current.startTime, .ulpOfOne)
        return overlap / min(previousDuration, currentDuration) >= 0.8
    }

    private func prunedDiarization(_ diarization: DiarizationResult, before pruneBefore: TimeInterval) -> DiarizationResult {
        let turns = diarization.turns.filter { $0.endTime > pruneBefore }
        let exclusiveTurns = diarization.exclusiveTurns.filter { $0.endTime > pruneBefore }
        let orderedSpeakerIDs = (turns + exclusiveTurns).reduce(into: [SpeakerID]()) { ids, turn in
            guard !ids.contains(turn.speaker) else { return }
            ids.append(turn.speaker)
        }
        let speakers = orderedSpeakerIDs.map { speakerID in
            diarization.speakers.first { $0.id == speakerID } ?? Speaker(id: speakerID)
        }
        let speakerVoiceEmbeddings = orderedSpeakerIDs.compactMap { speakerID in
            diarization.speakerVoiceEmbeddings.last { $0.speaker == speakerID }
        }
        return DiarizationResult(
            turns: turns,
            exclusiveTurns: exclusiveTurns,
            speakers: speakers,
            speakerVoiceEmbeddings: speakerVoiceEmbeddings,
            duration: diarization.duration,
            backend: diarization.backend,
            diagnostics: diarization.diagnostics
        )
    }

    private func mergedSpeakerVoiceEmbeddings(
        _ embeddings: [SpeakerVoiceEmbedding],
        orderedSpeakerIDs: [SpeakerID]
    ) -> [SpeakerVoiceEmbedding] {
        var embeddingsBySpeaker: [SpeakerID: SpeakerVoiceEmbedding] = [:]
        for embedding in embeddings where orderedSpeakerIDs.contains(embedding.speaker) {
            if let existing = embeddingsBySpeaker[embedding.speaker] {
                embeddingsBySpeaker[embedding.speaker] = existing.merged(with: embedding) ?? embedding
            } else {
                embeddingsBySpeaker[embedding.speaker] = embedding
            }
        }
        return orderedSpeakerIDs.compactMap { embeddingsBySpeaker[$0] }
    }

    private func snapshotByRestoringSpeakerAttribution(
        _ snapshot: StreamingTranscriptSnapshot
    ) -> StreamingTranscriptSnapshot {
        var restored = snapshot
        restored.stable = transcriptByRestoringSpeakerAttribution(snapshot.stable)
        return restored
    }

    private func transcriptByRestoringSpeakerAttribution(_ transcript: Transcript) -> Transcript {
        guard let previousStable = latestTranscriptSnapshot?.stable else {
            return transcript
        }
        let previousSegmentsByID = segmentsByID(previousStable.segments)
        let restorationOptions = diarizationRequest?.attributionRestorationOptions
            ?? SpeakerAttributionRestorationOptions()
        var restorationIndex: SpeakerAttributionRestorationIndex?
        var segments: [TranscriptSegment] = []
        segments.reserveCapacity(transcript.segments.count)

        for segment in transcript.segments {
            let segmentFingerprint = TranscriptSegmentFingerprint(segment: segment)
            if let previous = previousSegmentsByID[segment.id]?.first(where: {
                TranscriptSegmentFingerprint(segment: $0) == segmentFingerprint
            }) {
                segments.append(segmentByRestoringSpeakerAttribution(segment, from: previous))
            } else {
                if restorationIndex == nil {
                    restorationIndex = SpeakerAttributionRestorationIndex(
                        previousSegments: previousStable.segments,
                        options: restorationOptions
                    )
                }
                segments.append(segmentByRestoringOverlappingSpeakerAttribution(
                    segment,
                    using: restorationIndex ?? SpeakerAttributionRestorationIndex(
                        previousSegments: [],
                        options: restorationOptions
                    )
                ))
            }
        }
        return Transcript(
            segments: segments,
            language: transcript.language,
            duration: transcript.duration,
            backend: transcript.backend
        )
    }

    private func segmentsByID(_ segments: [TranscriptSegment]) -> [UUID: [TranscriptSegment]] {
        segments.reduce(into: [UUID: [TranscriptSegment]]()) { result, segment in
            result[segment.id, default: []].append(segment)
        }
    }

    private func segmentByRestoringSpeakerAttribution(
        _ segment: TranscriptSegment,
        from previous: TranscriptSegment
    ) -> TranscriptSegment {
        var restored = segment
        if restored.speaker == nil {
            restored.speaker = previous.speaker
        }
        if restored.words.count == previous.words.count {
            restored.words = zip(restored.words, previous.words).map { current, prior in
                var word = current
                if word.speaker == nil {
                    word.speaker = prior.speaker
                }
                return word
            }
        }
        return restored
    }

    private func segmentByRestoringOverlappingSpeakerAttribution(
        _ segment: TranscriptSegment,
        using restorationIndex: SpeakerAttributionRestorationIndex
    ) -> TranscriptSegment {
        guard !hasSpeakerAttribution(segment) else { return segment }
        guard !restorationIndex.isEmpty else { return segment }

        var restored = segment
        let segmentSpeaker = restorationIndex.bestSpeaker(for: segment)
        if !restored.words.isEmpty {
            restored.words = restored.words.map { word in
                var restoredWord = word
                restoredWord.speaker = restorationIndex.bestSpeaker(for: word) ?? segmentSpeaker
                return restoredWord
            }
        }
        restored.speaker = dominantSpeaker(in: restored.words)
            ?? segmentSpeaker
        return restored
    }

    private struct SpeakerAttributionRestorationIndex: Sendable {
        private let options: SpeakerAttributionRestorationOptions
        private var segmentReferences: [SegmentReference] = []
        private var wordReferences: [WordReference] = []
        private var segmentBuckets: [Int: [Int]] = [:]
        private var wordBuckets: [Int: [Int]] = [:]

        init(previousSegments: [TranscriptSegment], options: SpeakerAttributionRestorationOptions) {
            self.options = options

            for segment in previousSegments where Self.hasSpeakerAttribution(segment) {
                if let speaker = segment.speaker ?? Self.dominantSpeaker(in: segment.words) {
                    let reference = SegmentReference(
                        speaker: speaker,
                        startTime: segment.startTime,
                        endTime: segment.endTime
                    )
                    let index = segmentReferences.count
                    segmentReferences.append(reference)
                    insert(
                        index: index,
                        startTime: reference.startTime,
                        endTime: reference.endTime,
                        into: &segmentBuckets
                    )
                }

                for word in segment.words {
                    guard let speaker = word.speaker else { continue }
                    let reference = WordReference(
                        speaker: speaker,
                        startTime: word.startTime,
                        endTime: word.endTime
                    )
                    let index = wordReferences.count
                    wordReferences.append(reference)
                    insert(
                        index: index,
                        startTime: reference.startTime,
                        endTime: reference.endTime,
                        into: &wordBuckets
                    )
                }
            }
        }

        var isEmpty: Bool {
            segmentReferences.isEmpty && wordReferences.isEmpty
        }

        func bestSpeaker(for segment: TranscriptSegment) -> SpeakerID? {
            let candidates = segmentCandidateReferences(startTime: segment.startTime, endTime: segment.endTime)
            guard !candidates.isEmpty else { return nil }

            var bestBySpeaker: [SpeakerID: SpeakerScore] = [:]
            for candidate in candidates {
                guard let metrics = overlapMetrics(
                    currentStart: segment.startTime,
                    currentEnd: segment.endTime,
                    previousStart: candidate.startTime,
                    previousEnd: candidate.endTime
                ) else {
                    continue
                }
                guard metrics.currentCoverage >= options.minimumSegmentCoverage else { continue }
                let score = SpeakerScore(
                    speaker: candidate.speaker,
                    score: metrics.currentCoverage * 0.7 + min(metrics.previousCoverage, 1) * 0.3,
                    overlap: metrics.overlap,
                    previousCoverage: metrics.previousCoverage
                )
                if let existing = bestBySpeaker[candidate.speaker],
                   existing.score > score.score {
                    continue
                }
                bestBySpeaker[candidate.speaker] = score
            }

            var scores = Array(bestBySpeaker.values)
            if scores.count > 1 {
                scores.removeAll { $0.previousCoverage < 0.10 && $0.overlap < 0.5 }
            }
            return unambiguousSpeaker(from: scores)
        }

        func bestSpeaker(for word: TranscriptWord) -> SpeakerID? {
            let candidates = wordCandidateReferences(startTime: word.startTime, endTime: word.endTime)
            guard !candidates.isEmpty else { return nil }

            var overlapBySpeaker: [SpeakerID: TimeInterval] = [:]
            for candidate in candidates {
                let overlap = Self.intervalOverlap(
                    start: word.startTime,
                    end: word.endTime,
                    otherStart: candidate.startTime,
                    otherEnd: candidate.endTime
                )
                guard overlap > 0 else { continue }
                overlapBySpeaker[candidate.speaker, default: 0] += overlap
            }

            let duration = max(word.endTime - word.startTime, .ulpOfOne)
            let scores = overlapBySpeaker.map { speaker, overlap in
                SpeakerScore(
                    speaker: speaker,
                    score: overlap / duration,
                    overlap: overlap,
                    previousCoverage: 1
                )
            }.filter { score in
                score.score >= options.minimumWordCoverage
                    && score.overlap >= min(options.minimumOverlapDuration, duration * options.minimumWordCoverage)
            }

            return unambiguousSpeaker(from: scores)
        }

        private func insert(
            index: Int,
            startTime: TimeInterval,
            endTime: TimeInterval,
            into buckets: inout [Int: [Int]]
        ) {
            for bucket in bucketRange(startTime: startTime, endTime: endTime) {
                buckets[bucket, default: []].append(index)
            }
        }

        private func segmentCandidateReferences(
            startTime: TimeInterval,
            endTime: TimeInterval
        ) -> [SegmentReference] {
            candidateIndices(startTime: startTime, endTime: endTime, buckets: segmentBuckets).compactMap { index in
                guard segmentReferences.indices.contains(index) else { return nil }
                let reference = segmentReferences[index]
                return Self.intervalsOverlap(
                    start: startTime,
                    end: endTime,
                    otherStart: reference.startTime,
                    otherEnd: reference.endTime
                ) ? reference : nil
            }
        }

        private func wordCandidateReferences(
            startTime: TimeInterval,
            endTime: TimeInterval
        ) -> [WordReference] {
            candidateIndices(startTime: startTime, endTime: endTime, buckets: wordBuckets).compactMap { index in
                guard wordReferences.indices.contains(index) else { return nil }
                let reference = wordReferences[index]
                return Self.intervalsOverlap(
                    start: startTime,
                    end: endTime,
                    otherStart: reference.startTime,
                    otherEnd: reference.endTime
                ) ? reference : nil
            }
        }

        private func candidateIndices(
            startTime: TimeInterval,
            endTime: TimeInterval,
            buckets: [Int: [Int]]
        ) -> [Int] {
            var seen = Set<Int>()
            var output: [Int] = []
            for bucket in bucketRange(startTime: startTime, endTime: endTime) {
                for index in buckets[bucket] ?? [] where seen.insert(index).inserted {
                    output.append(index)
                }
            }
            return output
        }

        private func overlapMetrics(
            currentStart: TimeInterval,
            currentEnd: TimeInterval,
            previousStart: TimeInterval,
            previousEnd: TimeInterval
        ) -> OverlapMetrics? {
            let overlap = Self.intervalOverlap(
                start: currentStart,
                end: currentEnd,
                otherStart: previousStart,
                otherEnd: previousEnd
            )
            guard overlap > 0 else { return nil }

            let currentDuration = max(currentEnd - currentStart, .ulpOfOne)
            let previousDuration = max(previousEnd - previousStart, .ulpOfOne)
            return OverlapMetrics(
                overlap: overlap,
                currentCoverage: overlap / currentDuration,
                previousCoverage: overlap / previousDuration
            )
        }

        private func unambiguousSpeaker(from scores: [SpeakerScore]) -> SpeakerID? {
            let sorted = scores.sorted {
                if $0.score == $1.score {
                    return $0.overlap > $1.overlap
                }
                return $0.score > $1.score
            }
            guard let best = sorted.first else { return nil }
            if let competitor = sorted.dropFirst().first(where: { $0.speaker != best.speaker }),
               competitor.score >= best.score * options.ambiguityRatio {
                return nil
            }
            return best.speaker
        }

        private func bucketRange(startTime: TimeInterval, endTime: TimeInterval) -> ClosedRange<Int> {
            let start = min(startTime, endTime)
            let end = max(startTime, endTime)
            let first = Int(floor(start / options.timeBucketWidth))
            let adjustedEnd = end == start ? end : max(start, end - .ulpOfOne)
            let last = max(first, Int(floor(adjustedEnd / options.timeBucketWidth)))
            return first...last
        }

        private static func intervalsOverlap(
            start: TimeInterval,
            end: TimeInterval,
            otherStart: TimeInterval,
            otherEnd: TimeInterval
        ) -> Bool {
            start < otherEnd && otherStart < end
        }

        private static func intervalOverlap(
            start: TimeInterval,
            end: TimeInterval,
            otherStart: TimeInterval,
            otherEnd: TimeInterval
        ) -> TimeInterval {
            max(0, min(end, otherEnd) - max(start, otherStart))
        }

        private static func hasSpeakerAttribution(_ segment: TranscriptSegment) -> Bool {
            segment.speaker != nil || segment.words.contains { $0.speaker != nil }
        }

        private static func dominantSpeaker(in words: [TranscriptWord]) -> SpeakerID? {
            let durationsBySpeaker = words.reduce(into: [SpeakerID: TimeInterval]()) { durations, word in
                guard let speaker = word.speaker else { return }
                durations[speaker, default: 0] += max(0, word.endTime - word.startTime)
            }
            return durationsBySpeaker.max { lhs, rhs in lhs.value < rhs.value }?.key
        }

        private struct SegmentReference: Sendable {
            var speaker: SpeakerID
            var startTime: TimeInterval
            var endTime: TimeInterval
        }

        private struct WordReference: Sendable {
            var speaker: SpeakerID
            var startTime: TimeInterval
            var endTime: TimeInterval
        }

        private struct OverlapMetrics: Sendable {
            var overlap: TimeInterval
            var currentCoverage: Double
            var previousCoverage: Double
        }

        private struct SpeakerScore: Sendable {
            var speaker: SpeakerID
            var score: Double
            var overlap: TimeInterval
            var previousCoverage: Double
        }
    }

    private func dominantSpeaker(in words: [TranscriptWord]) -> SpeakerID? {
        let durationsBySpeaker = words.reduce(into: [SpeakerID: TimeInterval]()) { durations, word in
            guard let speaker = word.speaker else { return }
            durations[speaker, default: 0] += max(0, word.endTime - word.startTime)
        }
        return durationsBySpeaker.max { lhs, rhs in lhs.value < rhs.value }?.key
    }

    private func latestEnd(_ snapshot: StreamingTranscriptSnapshot) -> TimeInterval? {
        [
            latestEnd(snapshot.stable),
            latestEnd(snapshot.volatile),
            snapshot.volatileRange?.endTime
        ].compactMap { $0 }.max()
    }

    private func latestEnd(_ snapshot: StreamingDiarizationSnapshot) -> TimeInterval? {
        [
            latestEnd(snapshot.stable),
            latestEnd(snapshot.volatile),
            snapshot.volatileRange?.endTime
        ].compactMap { $0 }.max()
    }

    private func latestEnd(_ transcript: Transcript?) -> TimeInterval? {
        guard let transcript else { return nil }
        var ends = transcript.segments.map(\.endTime)
        if let duration = transcript.duration {
            ends.append(duration)
        }
        return ends.max()
    }

    private func latestEnd(_ diarization: DiarizationResult?) -> TimeInterval? {
        guard let diarization else { return nil }
        var ends = diarization.turns.map(\.endTime) + diarization.exclusiveTurns.map(\.endTime)
        ends.append(diarization.duration)
        return ends.max()
    }

    private func transcriptSegmentOrder(_ lhs: TranscriptSegment, _ rhs: TranscriptSegment) -> Bool {
        if lhs.startTime == rhs.startTime {
            return lhs.endTime < rhs.endTime
        }
        return lhs.startTime < rhs.startTime
    }

    private struct LockedStableAttribution: Sendable {
        var sourceSegment: TranscriptSegment
        var sourceFingerprint: TranscriptSegmentFingerprint
        var diarizationFingerprint: DiarizationEvidenceFingerprint
        var attributedSegments: [TranscriptSegment]
    }

    private struct DiarizationEvidenceFingerprint: Hashable, Sendable {
        var turns: [DiarizationTurnFingerprint]

        init(diarization: DiarizationResult, segment: TranscriptSegment) {
            let padding: TimeInterval = 0.25
            let start = max(0, segment.startTime - padding)
            let end = segment.endTime + padding
            turns = (diarization.turns + diarization.exclusiveTurns)
                .filter { turn in
                    turn.startTime < end && start < turn.endTime
                }
                .sorted { lhs, rhs in
                    if lhs.startTime == rhs.startTime {
                        if lhs.endTime == rhs.endTime {
                            return lhs.speaker.rawValue < rhs.speaker.rawValue
                        }
                        return lhs.endTime < rhs.endTime
                    }
                    return lhs.startTime < rhs.startTime
                }
                .map(DiarizationTurnFingerprint.init)
        }
    }

    private struct DiarizationTurnFingerprint: Hashable, Sendable {
        var speaker: SpeakerID
        var startTime: TimeInterval
        var endTime: TimeInterval
        var confidence: Double?
        var isOverlap: Bool
        var isExclusive: Bool
        var source: String?

        init(turn: SpeakerTurn) {
            speaker = turn.speaker
            startTime = turn.startTime
            endTime = turn.endTime
            confidence = turn.confidence
            isOverlap = turn.isOverlap
            isExclusive = turn.isExclusive
            source = turn.source
        }
    }

    private struct TranscriptSegmentFingerprint: Hashable, Sendable {
        var text: String
        var startTime: TimeInterval
        var endTime: TimeInterval
        var words: [TranscriptWordFingerprint]
        var confidence: Double?

        init(segment: TranscriptSegment) {
            text = segment.text
            startTime = segment.startTime
            endTime = segment.endTime
            words = segment.words.map(TranscriptWordFingerprint.init)
            confidence = segment.confidence
        }
    }

    private struct TranscriptWordFingerprint: Hashable, Sendable {
        var text: String
        var startTime: TimeInterval
        var endTime: TimeInterval
        var confidence: Double?

        init(word: TranscriptWord) {
            text = word.text
            startTime = word.startTime
            endTime = word.endTime
            confidence = word.confidence
        }
    }

    private struct SpeakerTurnFingerprint: Hashable, Sendable {
        var speaker: SpeakerID
        var startTime: TimeInterval
        var endTime: TimeInterval
        var isExclusive: Bool
        var source: String?

        init(turn: SpeakerTurn) {
            speaker = turn.speaker
            startTime = turn.startTime
            endTime = turn.endTime
            isExclusive = turn.isExclusive
            source = turn.source
        }
    }
}
