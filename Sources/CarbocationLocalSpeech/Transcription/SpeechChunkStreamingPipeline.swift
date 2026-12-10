import Foundation

@_spi(Internal) public enum SpeechChunkStreamingPipeline {
    public typealias ChunkTranscription = @Sendable (PreparedAudio, TranscriptionOptions) async throws -> Transcript
    @_spi(Internal) public typealias TimedChunkTranscription = @Sendable (SpeechAudioChunk, TranscriptionOptions) async throws -> Transcript
    @_spi(Internal) public typealias TimedChunkTranscriptionResult = @Sendable (SpeechAudioChunk, TranscriptionOptions) async throws -> StreamingChunkTranscriptionResult

    @_spi(Internal) public struct StreamingAlignmentWord: Hashable, Sendable {
        public var text: String
        public var startTime: TimeInterval
        public var endTime: TimeInterval
        public var confidence: Double?

        public init(
            text: String,
            startTime: TimeInterval,
            endTime: TimeInterval,
            confidence: Double? = nil
        ) {
            self.text = text
            self.startTime = startTime
            self.endTime = endTime
            self.confidence = confidence
        }
    }

    @_spi(Internal) public struct StreamingChunkTranscriptionResult: Hashable, Sendable {
        public var transcript: Transcript
        public var alignmentWords: [StreamingAlignmentWord]

        public init(
            transcript: Transcript,
            alignmentWords: [StreamingAlignmentWord] = []
        ) {
            self.transcript = transcript
            self.alignmentWords = alignmentWords
        }
    }

    public static func stream(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions,
        transcribe: @escaping ChunkTranscription
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        stream(
            audio: audio,
            backend: backend,
            options: options,
            transcribeTimedResult: { chunk, options in
                StreamingChunkTranscriptionResult(
                    transcript: try await transcribe(chunk.audio, options)
                )
            },
            voiceActivityDetector: nil,
            startupDiagnostics: []
        )
    }

    @_spi(Internal) public static func stream(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions,
        transcribeTimed transcribe: @escaping TimedChunkTranscription,
        voiceActivityDetector injectedVoiceActivityDetector: VoiceActivityDetecting? = nil,
        startupDiagnostics: [TranscriptionDiagnostic] = []
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        stream(
            audio: audio,
            backend: backend,
            options: options,
            transcribeTimedResult: { chunk, options in
                StreamingChunkTranscriptionResult(
                    transcript: try await transcribe(chunk, options)
                )
            },
            voiceActivityDetector: injectedVoiceActivityDetector,
            startupDiagnostics: startupDiagnostics
        )
    }

    @_spi(Internal) public static func stream(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions,
        transcribeTimedResult transcribe: @escaping TimedChunkTranscriptionResult,
        voiceActivityDetector injectedVoiceActivityDetector: VoiceActivityDetecting? = nil,
        startupDiagnostics: [TranscriptionDiagnostic] = []
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                continuation.yield(.started(backend))
                for diagnostic in startupDiagnostics {
                    continuation.yield(.diagnostic(diagnostic))
                }

                let detector: VoiceActivityDetecting? = options.transcription.voiceActivityDetection.mode == .disabled
                    ? nil
                    : injectedVoiceActivityDetector ?? EnergyVoiceActivityDetector(sensitivity: options.transcription.voiceActivityDetection.sensitivity)
                var committedSegments: [TranscriptSegment] = []
                var agreementState = LocalAgreementState(
                    policy: Self.resolvedCommitmentPolicy(options),
                    fallbackPolicy: Self.localAgreementFallbackPolicy(for: options)
                )

                do {
                    switch options.emulation.window {
                    case .vadUtterances(let configuration):
                        var chunker = SpeechChunker(configuration: configuration)
                        for try await chunk in audio {
                            try Task.checkCancellation()

                            if chunk.recoveryEvent != nil {
                                for emitted in chunker.finish() {
                                    try await process(
                                        emitted,
                                        backend: backend,
                                        options: options,
                                        transcribe: transcribe,
                                        committedSegments: &committedSegments,
                                        agreementState: &agreementState,
                                        continuation: continuation
                                    )
                                    resetVoiceActivityStateIfNeeded(detector, after: emitted)
                                }
                                chunker = SpeechChunker(configuration: configuration)
                                reportAudioCaptureRecoveryIfNeeded(for: chunk, detector: detector, continuation: continuation)
                            }
                            continuation.yield(.audioLevel(AudioLevelMeter.measure(samples: chunk.samples, time: chunk.startTime)))
                            let activity = try voiceActivity(for: chunk, detector: detector, continuation: continuation)

                            for emitted in chunker.append(chunk, activity: activity) {
                                try await process(
                                    emitted,
                                    backend: backend,
                                    options: options,
                                    transcribe: transcribe,
                                    committedSegments: &committedSegments,
                                    agreementState: &agreementState,
                                    continuation: continuation
                                )
                                resetVoiceActivityStateIfNeeded(detector, after: emitted)
                            }
                        }

                        for emitted in chunker.finish() {
                            try await process(
                                emitted,
                                backend: backend,
                                options: options,
                                transcribe: transcribe,
                                committedSegments: &committedSegments,
                                agreementState: &agreementState,
                                continuation: continuation
                            )
                            resetVoiceActivityStateIfNeeded(detector, after: emitted)
                        }
                    case .rollingBuffer(let maxDuration, let updateInterval, let overlap):
                        var window = SpeechRollingWindow(
                            maximumBufferDuration: maxDuration,
                            updateInterval: updateInterval,
                            overlapDuration: overlap
                        )
                        for try await chunk in audio {
                            try Task.checkCancellation()

                            if chunk.recoveryEvent != nil {
                                for emitted in window.finish() {
                                    try await process(
                                        emitted,
                                        backend: backend,
                                        options: options,
                                        transcribe: transcribe,
                                        committedSegments: &committedSegments,
                                        agreementState: &agreementState,
                                        continuation: continuation
                                    )
                                    resetVoiceActivityStateIfNeeded(detector, after: emitted)
                                }
                                window = SpeechRollingWindow(
                                    maximumBufferDuration: maxDuration,
                                    updateInterval: updateInterval,
                                    overlapDuration: overlap
                                )
                                reportAudioCaptureRecoveryIfNeeded(for: chunk, detector: detector, continuation: continuation)
                            }
                            continuation.yield(.audioLevel(AudioLevelMeter.measure(samples: chunk.samples, time: chunk.startTime)))
                            try reportVoiceActivityIfNeeded(for: chunk, detector: detector, continuation: continuation)

                            for emitted in window.append(chunk) {
                                try await process(
                                    emitted,
                                    backend: backend,
                                    options: options,
                                    transcribe: transcribe,
                                    committedSegments: &committedSegments,
                                    agreementState: &agreementState,
                                    continuation: continuation
                                )
                                resetVoiceActivityStateIfNeeded(detector, after: emitted)
                            }
                        }

                        for emitted in window.finish() {
                            try await process(
                                emitted,
                                backend: backend,
                                options: options,
                                transcribe: transcribe,
                                committedSegments: &committedSegments,
                                agreementState: &agreementState,
                                continuation: continuation
                            )
                            resetVoiceActivityStateIfNeeded(detector, after: emitted)
                        }
                    case .contextualRollingBuffer(let maxDuration, let updateInterval, let finalSilenceDelay):
                        try await streamContextualRollingBuffer(
                            audio: audio,
                            backend: backend,
                            options: options,
                            transcribe: transcribe,
                            detector: detector,
                            maximumBufferDuration: maxDuration,
                            updateInterval: updateInterval,
                            finalSilenceDelay: finalSilenceDelay,
                            continuation: continuation
                        )
                        return
                    }

                    flushPendingLocalAgreementIfNeeded(
                        backend: backend,
                        options: options,
                        committedSegments: &committedSegments,
                        agreementState: &agreementState,
                        continuation: continuation
                    )
                    continuation.yield(.completed(Transcript(
                        segments: committedSegments,
                        backend: backend
                    )))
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

    private static func voiceActivity(
        for chunk: AudioChunk,
        detector: VoiceActivityDetecting?,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) throws -> VoiceActivityEvent {
        guard let detector else {
            return VoiceActivityEvent(
                state: .speech,
                startTime: chunk.startTime,
                endTime: chunk.startTime + chunk.duration
            )
        }

        return try reportVoiceActivity(for: chunk, detector: detector, continuation: continuation)
    }

    private static func reportVoiceActivityIfNeeded(
        for chunk: AudioChunk,
        detector: VoiceActivityDetecting?,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) throws {
        guard let detector else { return }
        _ = try reportVoiceActivity(for: chunk, detector: detector, continuation: continuation)
    }

    private static func optionalVoiceActivity(
        for chunk: AudioChunk,
        detector: VoiceActivityDetecting?,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) throws -> VoiceActivityEvent? {
        guard let detector else { return nil }
        return try reportVoiceActivity(for: chunk, detector: detector, continuation: continuation)
    }

    private static func reportVoiceActivity(
        for chunk: AudioChunk,
        detector: VoiceActivityDetecting,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) throws -> VoiceActivityEvent {
        if let analyzer = detector as? VoiceActivityAnalyzing {
            let analysis = try analyzer.analyzeWithDiagnostics(chunk)
            for diagnostic in analysis.diagnostics {
                continuation.yield(.diagnostic(diagnostic))
            }
            continuation.yield(.voiceActivity(analysis.activity))
            return analysis.activity
        }

        let activity = try detector.analyze(chunk)
        continuation.yield(.voiceActivity(activity))
        return activity
    }

    private static func reportAudioCaptureRecoveryIfNeeded(
        for chunk: AudioChunk,
        detector: VoiceActivityDetecting?,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) {
        guard let event = chunk.recoveryEvent else { return }
        (detector as? VoiceActivityDetectionStateResetting)?.resetVoiceActivityState()
        continuation.yield(.diagnostic(TranscriptionDiagnostic(
            source: "audio.capture",
            message: audioCaptureRecoveryDiagnosticMessage(for: event),
            time: chunk.startTime
        )))
    }

    private static func audioCaptureRecoveryDiagnosticMessage(for event: AudioCaptureRecoveryEvent) -> String {
        var fields = [
            "recovery=\(event.reason.rawValue)",
            "attempt=\(event.attemptCount)"
        ]
        if let unavailableDuration = event.unavailableDuration {
            fields.append("unavailable=\(unavailableDuration.formattedStreamingDebug)s")
        }
        if let message = event.message, !message.isEmpty {
            fields.append("message=\(message)")
        }
        return fields.joined(separator: " ")
    }

    private static func resetVoiceActivityStateIfNeeded(
        _ detector: VoiceActivityDetecting?,
        after emitted: SpeechAudioChunk
    ) {
        guard emitted.isFinal else { return }
        (detector as? VoiceActivityDetectionStateResetting)?.resetVoiceActivityState()
    }

    private static func streamContextualRollingBuffer(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions,
        transcribe: @escaping TimedChunkTranscriptionResult,
        detector: VoiceActivityDetecting?,
        maximumBufferDuration: TimeInterval,
        updateInterval: TimeInterval,
        finalSilenceDelay: TimeInterval,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) async throws {
        let queue = CoalescingTranscriptionQueue()
        let committedFrontier = ContextualCommittedFrontier()

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await produceContextualRollingChunks(
                    audio: audio,
                    queue: queue,
                    committedFrontier: committedFrontier,
                    detector: detector,
                    usesNoVAD: options.transcription.voiceActivityDetection.mode == .disabled,
                    maximumBufferDuration: maximumBufferDuration,
                    updateInterval: updateInterval,
                    finalSilenceDelay: finalSilenceDelay,
                    continuation: continuation
                )
            }

            group.addTask {
                try await consumeQueuedTranscriptions(
                    queue: queue,
                    backend: backend,
                    options: options,
                    transcribe: transcribe,
                    committedFrontier: committedFrontier,
                    continuation: continuation
                )
            }

            do {
                while try await group.next() != nil {}
            } catch {
                group.cancelAll()
                await queue.fail(error)
                throw error
            }
        }
    }

    private static func produceContextualRollingChunks(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        queue: CoalescingTranscriptionQueue,
        committedFrontier: ContextualCommittedFrontier,
        detector: VoiceActivityDetecting?,
        usesNoVAD: Bool,
        maximumBufferDuration: TimeInterval,
        updateInterval: TimeInterval,
        finalSilenceDelay: TimeInterval,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) async throws {
        var window = SpeechContextualRollingWindow(
            maximumBufferDuration: maximumBufferDuration,
            updateInterval: updateInterval,
            finalSilenceDelay: finalSilenceDelay,
            voiceActivityMode: .leadingSilence
        )
        var frontierLowEnergyDuration: TimeInterval = 0
        var hasObservedNoVADActivity = false
        var noVADSilenceDuration: TimeInterval = 0
        var hasEmittedNoVADSilenceFlush = false

        do {
            for try await chunk in audio {
                try Task.checkCancellation()

                if chunk.recoveryEvent != nil {
                    if !(usesNoVAD && hasEmittedNoVADSilenceFlush) {
                        for emitted in window.finish() {
                            let queued = chunkWithFrontierIdle(
                                emitted,
                                usesNoVAD: usesNoVAD,
                                duration: frontierLowEnergyDuration
                            )
                            await queue.enqueue(queued)
                            resetVoiceActivityStateIfNeeded(detector, after: queued)
                        }
                    }
                    window = SpeechContextualRollingWindow(
                        maximumBufferDuration: maximumBufferDuration,
                        updateInterval: updateInterval,
                        finalSilenceDelay: finalSilenceDelay,
                        voiceActivityMode: .leadingSilence
                    )
                    frontierLowEnergyDuration = 0
                    hasObservedNoVADActivity = false
                    noVADSilenceDuration = 0
                    hasEmittedNoVADSilenceFlush = false
                    reportAudioCaptureRecoveryIfNeeded(for: chunk, detector: detector, continuation: continuation)
                }
                let level = AudioLevelMeter.measure(samples: chunk.samples, time: chunk.startTime)
                continuation.yield(.audioLevel(level))
                if usesNoVAD, isLowEnergyFrontier(level) {
                    frontierLowEnergyDuration += chunk.duration
                } else {
                    frontierLowEnergyDuration = 0
                }
                if usesNoVAD {
                    if isNoVADPauseLevel(level) {
                        if hasObservedNoVADActivity {
                            noVADSilenceDuration += chunk.duration
                        }
                    } else {
                        hasObservedNoVADActivity = true
                        noVADSilenceDuration = 0
                        hasEmittedNoVADSilenceFlush = false
                    }
                }
                let suppressRedundantNoVADIdleUpdate = usesNoVAD && hasEmittedNoVADSilenceFlush
                let shouldTriggerNoVADSilenceFlush = usesNoVAD
                    && hasObservedNoVADActivity
                    && !hasEmittedNoVADSilenceFlush
                    && noVADSilenceDuration >= finalSilenceDelay

                let activity = try optionalVoiceActivity(for: chunk, detector: detector, continuation: continuation)
                let result = window.append(chunk, activity: activity)
                if let audioGap = result.audioGap {
                    continuation.yield(.diagnostic(TranscriptionDiagnostic(
                        source: "streaming.pipeline",
                        message: "audio_gap=\(audioGap.formattedStreamingDebug)s",
                        time: chunk.startTime
                    )))
                }
                emitContextualWindowDiagnostics(result, continuation: continuation)

                var emittedAnyUpdateOnChunk = false
                for emitted in result.chunks {
                    if suppressRedundantNoVADIdleUpdate && !emitted.isFinal {
                        continue
                    }
                    let queued = chunkWithFrontierIdle(
                        emitted,
                        usesNoVAD: usesNoVAD,
                        duration: frontierLowEnergyDuration
                    )
                    await queue.enqueue(queued)
                    resetVoiceActivityStateIfNeeded(detector, after: queued)
                    emittedAnyUpdateOnChunk = true
                }

                if let silenceFlushTime = result.silenceFlushTime {
                    continuation.yield(.diagnostic(TranscriptionDiagnostic(
                        source: "streaming.pipeline",
                        message: "contextual_silence_flush=\(silenceFlushTime.formattedStreamingDebug)s",
                        time: silenceFlushTime
                    )))
                    await queue.enqueueFlushPending(time: silenceFlushTime)
                } else if shouldTriggerNoVADSilenceFlush {
                    hasEmittedNoVADSilenceFlush = true
                    if !emittedAnyUpdateOnChunk, let endpoint = window.emitEndpointUpdate() {
                        let queued = chunkWithFrontierIdle(
                            endpoint,
                            usesNoVAD: usesNoVAD,
                            duration: frontierLowEnergyDuration
                        )
                        await queue.enqueue(queued)
                    }
                    let silenceFlushTime = chunk.startTime + chunk.duration
                    continuation.yield(.diagnostic(TranscriptionDiagnostic(
                        source: "streaming.pipeline",
                        message: "contextual_silence_flush=\(silenceFlushTime.formattedStreamingDebug)s",
                        time: silenceFlushTime
                    )))
                    await queue.enqueueFlushPending(time: silenceFlushTime)
                }
                if let committedEndTime = await committedFrontier.endTime(),
                   let trimmedDuration = window.trimCommittedAudio(
                       before: committedEndTime,
                       contextPadding: 1.5
                   ) {
                    continuation.yield(.diagnostic(TranscriptionDiagnostic(
                        source: "streaming.pipeline",
                        message: "buffer_trim=\(trimmedDuration.formattedStreamingDebug)s",
                        time: committedEndTime
                    )))
                }
            }

            if !(usesNoVAD && hasEmittedNoVADSilenceFlush) {
                for emitted in window.finish() {
                    let queued = chunkWithFrontierIdle(
                        emitted,
                        usesNoVAD: usesNoVAD,
                        duration: frontierLowEnergyDuration
                    )
                    await queue.enqueue(queued)
                    resetVoiceActivityStateIfNeeded(detector, after: queued)
                }
            }
            await queue.finish()
        } catch {
            await queue.fail(error)
            throw error
        }
    }

    private static func consumeQueuedTranscriptions(
        queue: CoalescingTranscriptionQueue,
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions,
        transcribe: @escaping TimedChunkTranscriptionResult,
        committedFrontier: ContextualCommittedFrontier,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) async throws {
        var committedSegments: [TranscriptSegment] = []
        var textAgreementState = LocalAgreementState(
            policy: resolvedCommitmentPolicy(options),
            fallbackPolicy: localAgreementFallbackPolicy(for: options)
        )
        var wordAlignmentState = ContextualWordAlignmentState(policy: resolvedCommitmentPolicy(options))

        while let work = try await queue.next() {
            try Task.checkCancellation()
            switch work {
            case .transcribe(let emitted):
                try await processContextual(
                    emitted,
                    backend: backend,
                    options: options,
                    transcribe: transcribe,
                    committedSegments: &committedSegments,
                    textAgreementState: &textAgreementState,
                    wordAlignmentState: &wordAlignmentState,
                    continuation: continuation
                )
            case .transcribeAndFlush(let emitted, _):
                try await processContextual(
                    emitted,
                    backend: backend,
                    options: options,
                    transcribe: transcribe,
                    committedSegments: &committedSegments,
                    textAgreementState: &textAgreementState,
                    wordAlignmentState: &wordAlignmentState,
                    continuation: continuation
                )
                flushPendingContextualAgreementIfNeeded(
                    backend: backend,
                    options: options,
                    committedSegments: &committedSegments,
                    textAgreementState: &textAgreementState,
                    wordAlignmentState: &wordAlignmentState,
                    continuation: continuation
                )
            case .flushPending:
                flushPendingContextualAgreementIfNeeded(
                    backend: backend,
                    options: options,
                    committedSegments: &committedSegments,
                    textAgreementState: &textAgreementState,
                    wordAlignmentState: &wordAlignmentState,
                    continuation: continuation
                )
            }
            await committedFrontier.update(
                wordAlignmentState.lastCommittedEndTime ?? committedSegments.last?.endTime
            )
        }

        flushPendingContextualAgreementIfNeeded(
            backend: backend,
            options: options,
            committedSegments: &committedSegments,
            textAgreementState: &textAgreementState,
            wordAlignmentState: &wordAlignmentState,
            continuation: continuation
        )
        await committedFrontier.update(
            wordAlignmentState.lastCommittedEndTime ?? committedSegments.last?.endTime
        )
        continuation.yield(.completed(Transcript(
            segments: committedSegments,
            backend: backend
        )))
        continuation.finish()
    }

    private static func emitContextualWindowDiagnostics(
        _ result: SpeechContextualRollingWindow.AppendResult,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) {
        if let speechStartTime = result.speechStartTime {
            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                source: "streaming.pipeline",
                message: "speech_start=\(speechStartTime.formattedStreamingDebug)s",
                time: speechStartTime
            )))
        }

        if let leadingSilenceTrimmed = result.leadingSilenceTrimmed {
            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                source: "streaming.pipeline",
                message: "leading_silence_trimmed=\(leadingSilenceTrimmed.formattedStreamingDebug)s"
            )))
        }

        if let turnFinalTime = result.turnFinalTime {
            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                source: "streaming.pipeline",
                message: "turn_final=\(turnFinalTime.formattedStreamingDebug)s",
                time: turnFinalTime
            )))
        }
    }

    private static func process(
        _ emitted: SpeechAudioChunk,
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions,
        transcribe: TimedChunkTranscriptionResult,
        committedSegments: inout [TranscriptSegment],
        agreementState: inout LocalAgreementState,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) async throws {
        try Task.checkCancellation()

        let startedAt = Date()
        let transcriptionOptions = stableContextTranscriptionOptions(
            from: options.transcription,
            streamingOptions: options,
            committedSegments: committedSegments
        )
        let result = try await transcribe(emitted, transcriptionOptions)
        let transcript = result.transcript
        let processingDuration = Date().timeIntervalSince(startedAt)
        let segments = transcript.segments
            .map { offset($0, by: emitted.startTime) }
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        continuation.yield(.progress(TranscriptionProgress(
            processedDuration: emitted.startTime + emitted.audio.duration
        )))
        continuation.yield(.stats(TranscriptionStats(
            audioDuration: emitted.audio.duration,
            processingDuration: processingDuration,
            realTimeFactor: emitted.audio.duration > 0 ? processingDuration / emitted.audio.duration : nil,
            segmentCount: segments.count
        )))

        guard !segments.isEmpty else {
            return
        }

        if let staleReplay = staleReplayRejection(
            rawHypothesisText: segments.map(\.text).joined(separator: " "),
            emitted: emitted,
            options: options,
            committedSegments: committedSegments
        ) {
            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                source: "streaming.pipeline",
                message: staleReplay,
                time: emitted.startTime
            )))
            return
        }

        let candidateSegments = candidateSegments(
            from: segments,
            options: options,
            committedSegments: committedSegments
        )

        guard !candidateSegments.isEmpty else {
            return
        }

        if rejectsPathologicalRepetition(for: options),
           containsPathologicalRepetition(candidateSegments.map(\.text).joined(separator: " ")) {
            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                source: "streaming.pipeline",
                message: "hypothesis_rejected=repetition",
                time: emitted.startTime
            )))
            return
        }

        switch resolvedCommitmentPolicy(options) {
        case .immediate:
            commit(candidateSegments, backend: backend, committedSegments: &committedSegments, continuation: continuation)
            agreementState.reset()
        case .providerFinals, .silence:
            if emitted.isFinal {
                commit(candidateSegments, backend: backend, committedSegments: &committedSegments, continuation: continuation)
                agreementState.reset()
            } else {
                publishPartial(
                    candidateSegments,
                    backend: backend,
                    committedSegments: committedSegments,
                    continuation: continuation
                )
            }
        case .localAgreement:
            if emitted.isFinal {
                let didCommitFinal = commitFinalLocalAgreement(
                    candidateSegments,
                    backend: backend,
                    options: options,
                    committedSegments: &committedSegments,
                    agreementState: &agreementState,
                    allowsUnconfirmedFinalCommit: localAgreementAllowsUnconfirmedFinalCommit(for: options),
                    continuation: continuation
                )
                if didCommitFinal || localAgreementAllowsUnconfirmedFinalCommit(for: options) {
                    agreementState.reset()
                }
            } else {
                processLocalAgreement(
                    candidateSegments,
                    backend: backend,
                    options: options,
                    committedSegments: &committedSegments,
                    agreementState: &agreementState,
                    continuation: continuation
                )
            }
        case .automatic:
            if emitted.isFinal {
                commit(candidateSegments, backend: backend, committedSegments: &committedSegments, continuation: continuation)
                agreementState.reset()
            } else {
                publishPartial(
                    candidateSegments,
                    backend: backend,
                    committedSegments: committedSegments,
                    continuation: continuation
                )
            }
        }
    }

    private static func processContextual(
        _ emitted: SpeechAudioChunk,
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions,
        transcribe: TimedChunkTranscriptionResult,
        committedSegments: inout [TranscriptSegment],
        textAgreementState: inout LocalAgreementState,
        wordAlignmentState: inout ContextualWordAlignmentState,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) async throws {
        guard case .localAgreement = resolvedCommitmentPolicy(options) else {
            try await process(
                emitted,
                backend: backend,
                options: options,
                transcribe: transcribe,
                committedSegments: &committedSegments,
                agreementState: &textAgreementState,
                continuation: continuation
            )
            return
        }

        try Task.checkCancellation()

        let startedAt = Date()
        let transcriptionOptions = stableContextTranscriptionOptions(
            from: options.transcription,
            streamingOptions: options,
            committedSegments: committedSegments
        )
        let result = try await transcribe(emitted, transcriptionOptions)
        let transcript = result.transcript
        let processingDuration = Date().timeIntervalSince(startedAt)
        let segments = transcript.segments
            .map { offset($0, by: emitted.startTime) }
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let alignmentWords = result.alignmentWords
            .map { offset($0, by: emitted.startTime) }

        continuation.yield(.progress(TranscriptionProgress(
            processedDuration: emitted.startTime + emitted.audio.duration
        )))
        continuation.yield(.stats(TranscriptionStats(
            audioDuration: emitted.audio.duration,
            processingDuration: processingDuration,
            realTimeFactor: emitted.audio.duration > 0 ? processingDuration / emitted.audio.duration : nil,
            segmentCount: segments.count
        )))

        guard !segments.isEmpty else {
            return
        }

        let rawHypothesisText = segments.map(\.text).joined(separator: " ")
        if let staleReplay = staleReplayRejection(
            rawHypothesisText: rawHypothesisText,
            emitted: emitted,
            options: options,
            committedSegments: committedSegments
        ) {
            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                source: "streaming.pipeline",
                message: staleReplay,
                time: emitted.startTime
            )))
            return
        }

        if rejectsPathologicalRepetition(for: options),
           containsPathologicalRepetition(rawHypothesisText) {
            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                source: "streaming.pipeline",
                message: "hypothesis_rejected=repetition",
                time: emitted.startTime
            )))
            return
        }

        let words = contextualAlignmentWords(from: alignmentWords)
        guard !words.isEmpty else {
            if wordAlignmentState.shouldEmitTextFallbackDiagnostic() {
                continuation.yield(.diagnostic(TranscriptionDiagnostic(
                    source: "streaming.pipeline",
                    message: "alignment=text-fallback",
                    time: emitted.startTime
                )))
            }
            processContextualTextAgreement(
                segments,
                emitted: emitted,
                backend: backend,
                options: options,
                committedSegments: &committedSegments,
                agreementState: &textAgreementState,
                continuation: continuation
            )
            return
        }

        if wordAlignmentState.shouldEmitWordsDiagnostic() {
            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                source: "streaming.pipeline",
                message: "alignment=words",
                time: emitted.startTime
            )))
        }

        let update = wordAlignmentState.accept(words: words, isFinal: emitted.isFinal)
        if !update.committedWords.isEmpty {
            textAgreementState.reset()
            commitContextualWords(
                update.committedWords,
                backend: backend,
                options: options,
                committedSegments: &committedSegments,
                continuation: continuation
            )
        }

        emitContextualAlignmentDiagnostics(
            update,
            state: wordAlignmentState,
            time: emitted.startTime,
            continuation: continuation
        )

        if emitted.isFinal {
            if update.committedWords.isEmpty {
                continuation.yield(.snapshot(StreamingTranscriptSnapshot(
                    stable: Transcript(segments: committedSegments, backend: backend)
                )))
            }
            return
        }

        guard !update.volatileWords.isEmpty else {
            if update.committedWords.isEmpty {
                continuation.yield(.snapshot(StreamingTranscriptSnapshot(
                    stable: Transcript(segments: committedSegments, backend: backend)
                )))
            }
            return
        }

        publishContextualPartial(
            update.volatileWords,
            backend: backend,
            options: options,
            committedSegments: committedSegments,
            continuation: continuation
        )
    }

    private static func processContextualTextAgreement(
        _ segments: [TranscriptSegment],
        emitted: SpeechAudioChunk,
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions,
        committedSegments: inout [TranscriptSegment],
        agreementState: inout LocalAgreementState,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) {
        let candidateSegments = candidateSegments(
            from: segments,
            options: options,
            committedSegments: committedSegments
        )

        guard !candidateSegments.isEmpty else {
            return
        }

        if emitted.isFinal {
            let didCommitFinal = commitFinalLocalAgreement(
                candidateSegments,
                backend: backend,
                options: options,
                committedSegments: &committedSegments,
                agreementState: &agreementState,
                allowsUnconfirmedFinalCommit: localAgreementAllowsUnconfirmedFinalCommit(for: options),
                continuation: continuation
            )
            if didCommitFinal || localAgreementAllowsUnconfirmedFinalCommit(for: options) {
                agreementState.reset()
            }
        } else {
            processLocalAgreement(
                candidateSegments,
                backend: backend,
                options: options,
                committedSegments: &committedSegments,
                agreementState: &agreementState,
                continuation: continuation
            )
        }
    }

    private static func candidateSegments(
        from segments: [TranscriptSegment],
        options: StreamingTranscriptionOptions,
        committedSegments: [TranscriptSegment]
    ) -> [TranscriptSegment] {
        switch options.emulation.window {
        case .contextualRollingBuffer:
            return contextualCandidateSegments(
                from: segments,
                committedSegments: committedSegments
            )
        case .rollingBuffer, .vadUtterances:
            let overlapDuration = options.emulation.overlapDeduplication
                ? options.emulation.window.overlapDuration
                : 0
            return segments.compactMap { segment in
                removeCommittedOverlap(
                    from: segment,
                    committedSegments: committedSegments,
                    overlapDuration: overlapDuration
                )
            }
        }
    }

    private static func contextualCandidateSegments(
        from segments: [TranscriptSegment],
        committedSegments: [TranscriptSegment]
    ) -> [TranscriptSegment] {
        guard let firstSegment = segments.first,
              let lastSegment = segments.last else {
            return []
        }

        let hypothesis = segments.map(\.text).joined(separator: " ")
        let trimResult = removeCommittedContextPrefix(
            in: hypothesis,
            after: committedSegments
        )
        let candidateText = trimResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidateText.isEmpty else { return [] }

        let startTime = estimateStartTime(
            afterRemovingPrefixTokenCount: trimResult.removedTokenCount,
            from: hypothesis,
            firstSegment: firstSegment,
            lastSegment: lastSegment
        )

        return [TranscriptSegment(
            text: candidateText,
            startTime: startTime,
            endTime: max(startTime, lastSegment.endTime)
        )]
    }

    private static func commitFinalLocalAgreement(
        _ segments: [TranscriptSegment],
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions,
        committedSegments: inout [TranscriptSegment],
        agreementState: inout LocalAgreementState,
        allowsUnconfirmedFinalCommit: Bool,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) -> Bool {
        let joinedText = segments.map(\.text).joined(separator: " ")
        let finalHypothesis: String
        switch options.emulation.window {
        case .contextualRollingBuffer:
            // `contextualCandidateSegments` already stripped committed context prefix once.
            finalHypothesis = joinedText.trimmingCharacters(in: .whitespacesAndNewlines)
        case .rollingBuffer, .vadUtterances:
            finalHypothesis = removeCommittedPrefixForWindow(
                in: joinedText,
                after: committedSegments,
                options: options
            )
        }
        let mergedFinalText = allowsUnconfirmedFinalCommit
            ? agreementState.flush(currentHypothesis: finalHypothesis)
            : agreementState.flushConfirmed(
                currentHypothesis: finalHypothesis,
                clearWhenEmpty: false
            )
        let finalText: String
        if case .contextualRollingBuffer = options.emulation.window,
           !allowsUnconfirmedFinalCommit {
            finalText = mergedFinalText.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            finalText = removeCommittedPrefixForWindow(
                in: mergedFinalText,
                after: committedSegments,
                options: options
            )
        }

        guard !finalText.isEmpty,
              let firstSegment = segments.first,
              let lastSegment = segments.last else {
            continuation.yield(.snapshot(StreamingTranscriptSnapshot(
                stable: Transcript(segments: committedSegments, backend: backend)
            )))
            return false
        }

        let minimumStartTime = committedSegments.last.map { max($0.startTime, $0.endTime) } ?? 0
        let startTime = max(firstSegment.startTime, minimumStartTime)
        let endTime = max(startTime, lastSegment.endTime)

        commit(
            [TranscriptSegment(
                text: finalText,
                startTime: startTime,
                endTime: endTime
            )],
            backend: backend,
            committedSegments: &committedSegments,
            continuation: continuation
        )
        return true
    }

    private static func commit(
        _ segments: [TranscriptSegment],
        backend: SpeechBackendDescriptor,
        committedSegments: inout [TranscriptSegment],
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) {
        for segment in segments {
            committedSegments.append(segment)
        }
        continuation.yield(.snapshot(StreamingTranscriptSnapshot(
            stable: Transcript(segments: committedSegments, backend: backend)
        )))
    }

    private static func flushPendingLocalAgreementIfNeeded(
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions,
        committedSegments: inout [TranscriptSegment],
        agreementState: inout LocalAgreementState,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) {
        guard case .localAgreement = resolvedCommitmentPolicy(options) else {
            return
        }
        let pending = agreementState.flushPendingWithTimeRange()
        let finalText = removeCommittedPrefixForWindow(
            in: pending.text,
            after: committedSegments,
            options: options
        )
        guard !finalText.isEmpty else {
            continuation.yield(.snapshot(StreamingTranscriptSnapshot(
                stable: Transcript(segments: committedSegments, backend: backend)
            )))
            return
        }

        let minimumStartTime = committedSegments.last.map { max($0.startTime, $0.endTime) } ?? 0
        let startTime = max(pending.timeRange?.startTime ?? minimumStartTime, minimumStartTime)
        let endTime = max(startTime, pending.timeRange?.endTime ?? startTime)
        commit(
            [TranscriptSegment(
                text: finalText,
                startTime: startTime,
                endTime: endTime
            )],
            backend: backend,
            committedSegments: &committedSegments,
            continuation: continuation
        )
    }

    private static func processLocalAgreement(
        _ segments: [TranscriptSegment],
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions,
        committedSegments: inout [TranscriptSegment],
        agreementState: inout LocalAgreementState,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) {
        let joinedText = segments.map(\.text).joined(separator: " ")
        let hypothesis: String
        switch options.emulation.window {
        case .contextualRollingBuffer:
            // `contextualCandidateSegments` already stripped committed context prefix once.
            // Re-stripping here would drop legitimate repeated phrases at the boundary.
            hypothesis = joinedText.trimmingCharacters(in: .whitespacesAndNewlines)
        case .rollingBuffer, .vadUtterances:
            hypothesis = removeCommittedPrefixForWindow(
                in: joinedText,
                after: committedSegments,
                options: options
            )
        }
        let agreement = agreementState.accept(hypothesis: hypothesis)

        var volatileStartTimeOverride: TimeInterval?
        if !agreement.confirmedPrefix.isEmpty,
           let firstSegment = segments.first,
           let lastSegment = segments.last {
            let confirmedPrefix: String
            switch options.emulation.window {
            case .contextualRollingBuffer:
                confirmedPrefix = agreement.confirmedPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
            case .rollingBuffer, .vadUtterances:
                confirmedPrefix = removeCommittedPrefixForWindow(
                    in: agreement.confirmedPrefix,
                    after: committedSegments,
                    options: options
                )
            }
            if !confirmedPrefix.isEmpty {
                // Keep committed segment start/end times monotonic and proportional to the
                // confirmed prefix so downstream attribution never reorders clauses and the
                // audio-trim frontier does not advance past unconfirmed volatile speech.
                let minimumStartTime = committedSegments.last.map { max($0.startTime, $0.endTime) } ?? 0
                let startTime = max(firstSegment.startTime, minimumStartTime)
                let windowEndTime = max(startTime, lastSegment.endTime)
                let endTime = estimateConfirmedEndTime(
                    confirmedPrefix: confirmedPrefix,
                    unconfirmedText: agreement.unconfirmedText,
                    startTime: startTime,
                    windowEndTime: windowEndTime
                )
                let segment = TranscriptSegment(
                    text: confirmedPrefix,
                    startTime: startTime,
                    endTime: endTime
                )
                committedSegments.append(segment)
                volatileStartTimeOverride = endTime
            }
        }

        guard !agreement.unconfirmedText.isEmpty,
              let firstSegment = segments.first,
              let lastSegment = segments.last
        else {
            agreementState.clearPendingTimeRange()
            continuation.yield(.snapshot(StreamingTranscriptSnapshot(
                stable: Transcript(segments: committedSegments, backend: backend)
            )))
            return
        }

        let minimumVolatileStartTime = committedSegments.last.map { max($0.startTime, $0.endTime) } ?? 0
        let volatileStartTime = max(volatileStartTimeOverride ?? firstSegment.startTime, minimumVolatileStartTime)
        let volatileEndTime = max(volatileStartTime, lastSegment.endTime)
        agreementState.setPendingTimeRange(startTime: volatileStartTime, endTime: volatileEndTime)

        publishPartial(
            [TranscriptSegment(
                text: agreement.unconfirmedText,
                startTime: volatileStartTime,
                endTime: volatileEndTime
            )],
            backend: backend,
            committedSegments: committedSegments,
            continuation: continuation
        )
    }

    private static func estimateConfirmedEndTime(
        confirmedPrefix: String,
        unconfirmedText: String,
        startTime: TimeInterval,
        windowEndTime: TimeInterval
    ) -> TimeInterval {
        let clampedWindowEnd = max(startTime, windowEndTime)
        let trimmedUnconfirmed = unconfirmedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUnconfirmed.isEmpty else {
            return clampedWindowEnd
        }

        let confirmedTokenCount = tokens(in: confirmedPrefix).count
        let unconfirmedTokenCount = tokens(in: trimmedUnconfirmed).count
        let totalTokenCount = confirmedTokenCount + unconfirmedTokenCount
        guard confirmedTokenCount > 0, totalTokenCount > 0 else {
            return clampedWindowEnd
        }

        let remainingDuration = max(0, clampedWindowEnd - startTime)
        let ratio = min(1.0, max(0.0, Double(confirmedTokenCount) / Double(totalTokenCount)))
        return min(clampedWindowEnd, startTime + remainingDuration * ratio)
    }

    private static func publishPartial(
        _ segments: [TranscriptSegment],
        backend: SpeechBackendDescriptor,
        committedSegments: [TranscriptSegment],
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) {
        guard let firstSegment = segments.first,
              let lastSegment = segments.last else {
            return
        }

        let volatile = Transcript(
            segments: [TranscriptSegment(
                text: segments.map(\.text).joined(separator: " "),
                startTime: firstSegment.startTime,
                endTime: lastSegment.endTime
            )],
            backend: backend
        )
        continuation.yield(.snapshot(StreamingTranscriptSnapshot(
            stable: Transcript(segments: committedSegments, backend: backend),
            volatile: volatile,
            volatileRange: TranscriptTimeRange(startTime: firstSegment.startTime, endTime: lastSegment.endTime)
        )))
    }

    private static func commitContextualWords(
        _ words: [ContextualAlignedWord],
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions,
        committedSegments: inout [TranscriptSegment],
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) {
        guard var segment = contextualSegment(
            from: words,
            includeWords: options.transcription.timestampMode == .words
        ) else {
            return
        }

        // Keep committed segment start times monotonic so downstream timestamp
        // sorting (e.g. speaker attribution merges) can never retroactively reorder
        // a newly committed segment ahead of an already-committed one.
        if let previousStartTime = committedSegments.last?.startTime,
           segment.startTime < previousStartTime {
            segment.startTime = previousStartTime
            segment.endTime = max(segment.startTime, segment.endTime)
        }

        committedSegments.append(segment)
        continuation.yield(.snapshot(StreamingTranscriptSnapshot(
            stable: Transcript(segments: committedSegments, backend: backend)
        )))
    }

    private static func publishContextualPartial(
        _ words: [ContextualAlignedWord],
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions,
        committedSegments: [TranscriptSegment],
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) {
        let cleaned = removeCommittedStablePrefix(from: words, committedSegments: committedSegments)
        if cleaned.removedWordCount > 0 {
            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                source: "streaming.pipeline",
                message: "volatile_trim=\(cleaned.removedWordCount)",
                time: words.first?.startTime
            )))
        }

        guard let segment = contextualSegment(
            from: cleaned.words,
            includeWords: options.transcription.timestampMode == .words
        ) else {
            continuation.yield(.snapshot(StreamingTranscriptSnapshot(
                stable: Transcript(segments: committedSegments, backend: backend)
            )))
            return
        }

        let volatile = Transcript(segments: [segment], backend: backend)
        continuation.yield(.snapshot(StreamingTranscriptSnapshot(
            stable: Transcript(segments: committedSegments, backend: backend),
            volatile: volatile,
            volatileRange: TranscriptTimeRange(startTime: segment.startTime, endTime: segment.endTime)
        )))
    }

    private static func contextualSegment(
        from words: [ContextualAlignedWord],
        includeWords: Bool
    ) -> TranscriptSegment? {
        guard let firstWord = words.first,
              let lastWord = words.last else {
            return nil
        }

        let text = joinedWordText(words.map(\.text))
        guard !text.isEmpty else { return nil }

        return TranscriptSegment(
            text: text,
            startTime: firstWord.startTime,
            endTime: max(firstWord.startTime, lastWord.endTime),
            words: includeWords ? words.map { word in
                TranscriptWord(
                    text: word.text,
                    startTime: word.startTime,
                    endTime: word.endTime,
                    confidence: word.word.confidence
                )
            } : []
        )
    }

    private static func removeCommittedStablePrefix(
        from words: [ContextualAlignedWord],
        committedSegments: [TranscriptSegment]
    ) -> (words: [ContextualAlignedWord], removedWordCount: Int) {
        let removedWordCount = committedStablePrefixOverlapWordCount(
            in: words,
            committedSegments: committedSegments
        )
        guard removedWordCount > 0 else {
            return (words, 0)
        }
        return (Array(words.dropFirst(removedWordCount)), removedWordCount)
    }

    private static func committedStablePrefixOverlapWordCount(
        in words: [ContextualAlignedWord],
        committedSegments: [TranscriptSegment]
    ) -> Int {
        guard !words.isEmpty, !committedSegments.isEmpty else { return 0 }

        let maximumStableSuffixUnitCount = 160
        let minimumOverlapUnitCount = 2
        let committedUnits = alignmentUnits(
            in: committedSegments.suffix(8).map(\.text).joined(separator: " ")
        )
        let stableSuffixUnits = committedUnits.count > maximumStableSuffixUnitCount
            ? Array(committedUnits.suffix(maximumStableSuffixUnitCount))
            : committedUnits
        let volatileUnits = contextualWordUnits(from: words)
        let maximumOverlapUnitCount = min(stableSuffixUnits.count, volatileUnits.count)
        guard maximumOverlapUnitCount >= minimumOverlapUnitCount else { return 0 }

        for unitCount in stride(from: maximumOverlapUnitCount, through: minimumOverlapUnitCount, by: -1) {
            let committedSuffix = stableSuffixUnits.suffix(unitCount)
            let volatilePrefix = volatileUnits.prefix(unitCount)
            guard let lastVolatileUnit = volatilePrefix.last,
                  lastVolatileUnit.isWordEnd,
                  zip(committedSuffix, volatilePrefix).allSatisfy({
                      tokensAreEquivalent($0.0, $0.1.value)
                  }) else {
                continue
            }
            return lastVolatileUnit.wordIndex + 1
        }

        return 0
    }

    private static func flushPendingContextualAgreementIfNeeded(
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions,
        committedSegments: inout [TranscriptSegment],
        textAgreementState: inout LocalAgreementState,
        wordAlignmentState: inout ContextualWordAlignmentState,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) {
        guard case .localAgreement = resolvedCommitmentPolicy(options) else {
            return
        }

        if wordAlignmentState.hasSeenWords {
            let pendingWords = wordAlignmentState.flushPending()
            guard !pendingWords.isEmpty else {
                continuation.yield(.snapshot(StreamingTranscriptSnapshot(
                    stable: Transcript(segments: committedSegments, backend: backend)
                )))
                return
            }
            commitContextualWords(
                pendingWords,
                backend: backend,
                options: options,
                committedSegments: &committedSegments,
                continuation: continuation
            )
            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                source: "streaming.pipeline",
                message: contextualAlignmentDiagnostic(
                    committedFrontier: wordAlignmentState.lastCommittedEndTime,
                    wordsCommitted: pendingWords.count,
                    volatileWords: 0,
                    frontierDropped: 0
                ),
                time: pendingWords.first?.startTime
            )))
            return
        }

        flushPendingLocalAgreementIfNeeded(
            backend: backend,
            options: options,
            committedSegments: &committedSegments,
            agreementState: &textAgreementState,
            continuation: continuation
        )
    }

    private static func emitContextualAlignmentDiagnostics(
        _ update: ContextualAlignmentUpdate,
        state: ContextualWordAlignmentState,
        time: TimeInterval,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) {
        continuation.yield(.diagnostic(TranscriptionDiagnostic(
            source: "streaming.pipeline",
            message: contextualAlignmentDiagnostic(
                committedFrontier: state.lastCommittedEndTime,
                wordsCommitted: update.committedWords.count,
                volatileWords: update.volatileWords.count,
                frontierDropped: update.frontierDroppedWordCount
            ),
            time: time
        )))
    }

    private static func contextualAlignmentDiagnostic(
        committedFrontier: TimeInterval?,
        wordsCommitted: Int,
        volatileWords: Int,
        frontierDropped: Int
    ) -> String {
        [
            "committed_frontier=\((committedFrontier ?? 0).formattedStreamingDebug)s",
            "words_committed=\(wordsCommitted)",
            "volatile_words=\(volatileWords)",
            "frontier_drop=\(frontierDropped)"
        ].joined(separator: " ")
    }

    private static func removeCommittedPrefixForWindow(
        in text: String,
        after committedSegments: [TranscriptSegment],
        options: StreamingTranscriptionOptions
    ) -> String {
        switch options.emulation.window {
        case .contextualRollingBuffer:
            return removeCommittedContextPrefix(
                in: text,
                after: committedSegments
            ).text
        case .rollingBuffer, .vadUtterances:
            return removeCommittedTextPrefix(
                in: text,
                after: committedSegments
            )
        }
    }

    private static func removeCommittedTextPrefix(
        in text: String,
        after committedSegments: [TranscriptSegment]
    ) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        let committedText = committedOverlapText(from: committedSegments)
        let trimResult = trimDuplicatePrefix(in: text, after: committedText)
        guard trimResult.removedTokenCount > 0 else {
            return text
        }

        return trimResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func resolvedCommitmentPolicy(_ options: StreamingTranscriptionOptions) -> TranscriptCommitmentPolicy {
        switch options.commitment {
        case .automatic:
            switch options.emulation.window {
            case .rollingBuffer, .contextualRollingBuffer:
                return .localAgreement(iterations: 2)
            case .vadUtterances:
                return .providerFinals
            }
        case .providerFinals, .localAgreement, .silence, .immediate:
            return options.commitment
        }
    }

    private static func stableContextTranscriptionOptions(
        from transcriptionOptions: TranscriptionOptions,
        streamingOptions: StreamingTranscriptionOptions,
        committedSegments: [TranscriptSegment]
    ) -> TranscriptionOptions {
        guard usesStablePromptContext(for: streamingOptions),
              let stableContext = stablePromptContext(from: committedSegments) else {
            return transcriptionOptions
        }

        var updated = transcriptionOptions
        if let initialPrompt = transcriptionOptions.initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
           !initialPrompt.isEmpty {
            updated.initialPrompt = "\(initialPrompt)\n\(stableContext)"
        } else {
            updated.initialPrompt = stableContext
        }
        return updated
    }

    private static func usesStablePromptContext(for options: StreamingTranscriptionOptions) -> Bool {
        switch options.emulation.window {
        case .rollingBuffer, .contextualRollingBuffer:
            return true
        case .vadUtterances:
            return false
        }
    }

    private static func stablePromptContext(from committedSegments: [TranscriptSegment]) -> String? {
        let committedText = committedSegments
            .map(\.text)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !committedText.isEmpty else { return nil }

        let maximumTokenCount = 96
        let textTokens = tokens(in: committedText)
        guard textTokens.count > maximumTokenCount else {
            return "Previous stable transcript:\n\(committedText)"
        }

        let suffixStart = textTokens[textTokens.count - maximumTokenCount].range.lowerBound
        let suffix = String(committedText[suffixStart...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !suffix.isEmpty else { return nil }
        return "Previous stable transcript:\n\(suffix)"
    }

    private static func localAgreementFallbackPolicy(for options: StreamingTranscriptionOptions) -> LocalAgreementFallbackPolicy {
        switch options.emulation.window {
        case .contextualRollingBuffer:
            return .shiftedWindowPrefix
        case .rollingBuffer, .vadUtterances:
            return .shiftedWindowOrPreviousHypothesis
        }
    }

    private static func localAgreementAllowsUnconfirmedFinalCommit(for options: StreamingTranscriptionOptions) -> Bool {
        switch options.emulation.window {
        case .contextualRollingBuffer:
            return false
        case .rollingBuffer, .vadUtterances:
            return true
        }
    }

    private static func rejectsPathologicalRepetition(for options: StreamingTranscriptionOptions) -> Bool {
        switch options.emulation.window {
        case .contextualRollingBuffer:
            return true
        case .rollingBuffer, .vadUtterances:
            return false
        }
    }

    private static let noVADStaleReplayMinimumFrontierIdleDuration: TimeInterval = 1.0
    private static let noVADStaleReplayRMSFloor: Float = 0.002
    private static let noVADStaleReplayPeakFloor: Float = 0.008
    private static let noVADPauseRMSFloor: Float = 0.006
    private static let noVADPausePeakFloor: Float = 0.015
    private static let staleReplayMinimumCandidateTokenCount = 6
    private static let staleReplayMinimumMatchedTokenCount = 6
    private static let staleReplayMinimumOverlapRatio = 0.70
    private static let staleReplayMaximumTrailingUnmatchedTokenCount = 2

    private static func isLowEnergyFrontier(_ level: AudioLevel) -> Bool {
        level.rms <= noVADStaleReplayRMSFloor && level.peak <= noVADStaleReplayPeakFloor
    }

    private static func isNoVADPauseLevel(_ level: AudioLevel) -> Bool {
        level.rms <= noVADPauseRMSFloor && level.peak <= noVADPausePeakFloor
    }

    private static func chunkWithFrontierIdle(
        _ chunk: SpeechAudioChunk,
        usesNoVAD: Bool,
        duration: TimeInterval
    ) -> SpeechAudioChunk {
        guard usesNoVAD else { return chunk }
        var updated = chunk
        updated.frontierLowEnergyDuration = duration
        return updated
    }

    private static func staleReplayRejection(
        rawHypothesisText: String,
        emitted: SpeechAudioChunk,
        options: StreamingTranscriptionOptions,
        committedSegments: [TranscriptSegment]
    ) -> String? {
        guard options.transcription.voiceActivityDetection.mode == .disabled,
              case .contextualRollingBuffer = options.emulation.window,
              !emitted.isFinal,
              !usesImmediateCommitment(options),
              emitted.frontierLowEnergyDuration >= noVADStaleReplayMinimumFrontierIdleDuration,
              let analysis = staleReplayAnalysis(
                  candidateText: rawHypothesisText,
                  committedSegments: committedSegments
              )
        else {
            return nil
        }

        return [
            "hypothesis_rejected=stale_replay",
            "overlap=\(analysis.overlapRatio.formattedStreamingDebug)",
            "matched=\(analysis.matchedTokenCount)/\(analysis.candidateTokenCount)",
            "frontier_idle=\(emitted.frontierLowEnergyDuration.formattedStreamingDebug)s",
            "trailing_unmatched=\(analysis.trailingUnmatchedTokenCount)"
        ].joined(separator: " ")
    }

    private static func usesImmediateCommitment(_ options: StreamingTranscriptionOptions) -> Bool {
        if case .immediate = resolvedCommitmentPolicy(options) {
            return true
        }
        return false
    }

    private static func staleReplayAnalysis(
        candidateText: String,
        committedSegments: [TranscriptSegment]
    ) -> StaleReplayAnalysis? {
        let candidateTokens = tokens(in: candidateText).map(\.normalized)
        guard candidateTokens.count >= staleReplayMinimumCandidateTokenCount else {
            return nil
        }

        let committedText = committedSegments
            .map(\.text)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let committedTokens = Array(tokens(in: committedText).suffix(200)).map(\.normalized)
        guard committedTokens.count >= staleReplayMinimumMatchedTokenCount else {
            return nil
        }

        let matchedCandidateIndices = longestCommonSubsequenceCandidateIndices(
            candidateTokens: candidateTokens,
            committedTokens: committedTokens
        )
        guard let lastMatchedCandidateIndex = matchedCandidateIndices.last else {
            return nil
        }

        let matchedTokenCount = matchedCandidateIndices.count
        let overlapRatio = Double(matchedTokenCount) / Double(candidateTokens.count)
        let trailingUnmatchedTokenCount = candidateTokens.count - lastMatchedCandidateIndex - 1
        guard matchedTokenCount >= staleReplayMinimumMatchedTokenCount,
              overlapRatio >= staleReplayMinimumOverlapRatio,
              trailingUnmatchedTokenCount <= staleReplayMaximumTrailingUnmatchedTokenCount else {
            return nil
        }

        return StaleReplayAnalysis(
            overlapRatio: overlapRatio,
            matchedTokenCount: matchedTokenCount,
            candidateTokenCount: candidateTokens.count,
            trailingUnmatchedTokenCount: trailingUnmatchedTokenCount
        )
    }

    private static func longestCommonSubsequenceCandidateIndices(
        candidateTokens: [String],
        committedTokens: [String]
    ) -> [Int] {
        guard !candidateTokens.isEmpty, !committedTokens.isEmpty else {
            return []
        }

        var lengths = Array(
            repeating: Array(repeating: 0, count: candidateTokens.count + 1),
            count: committedTokens.count + 1
        )

        for committedIndex in 0..<committedTokens.count {
            for candidateIndex in 0..<candidateTokens.count {
                if tokensAreEquivalent(committedTokens[committedIndex], candidateTokens[candidateIndex]) {
                    lengths[committedIndex + 1][candidateIndex + 1] = lengths[committedIndex][candidateIndex] + 1
                } else {
                    lengths[committedIndex + 1][candidateIndex + 1] = max(
                        lengths[committedIndex][candidateIndex + 1],
                        lengths[committedIndex + 1][candidateIndex]
                    )
                }
            }
        }

        var committedIndex = committedTokens.count
        var candidateIndex = candidateTokens.count
        var matchedCandidateIndices: [Int] = []

        while committedIndex > 0, candidateIndex > 0 {
            let currentCommitted = committedTokens[committedIndex - 1]
            let currentCandidate = candidateTokens[candidateIndex - 1]
            if tokensAreEquivalent(currentCommitted, currentCandidate),
               lengths[committedIndex][candidateIndex] == lengths[committedIndex - 1][candidateIndex - 1] + 1 {
                matchedCandidateIndices.append(candidateIndex - 1)
                committedIndex -= 1
                candidateIndex -= 1
            } else if lengths[committedIndex - 1][candidateIndex] >= lengths[committedIndex][candidateIndex - 1] {
                committedIndex -= 1
            } else {
                candidateIndex -= 1
            }
        }

        return matchedCandidateIndices.reversed()
    }

    private static func splitConfirmedPrefix(
        in text: String,
        tokenCount: Int
    ) -> (prefix: String, remainder: String) {
        let tokens = tokens(in: text)
        guard tokenCount > 0, tokenCount <= tokens.count else {
            return ("", text.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let prefixEnd = endIndexIncludingTrailingPunctuation(
            after: tokens[tokenCount - 1].range.upperBound,
            in: text
        )
        let prefix = String(text[..<prefixEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
        let remainder = trimLeadingOverlapSeparators(String(text[prefixEnd...]))
        return (prefix, remainder)
    }

    private static func endIndexIncludingTrailingPunctuation(
        after index: String.Index,
        in text: String
    ) -> String.Index {
        var endIndex = index
        while endIndex < text.endIndex {
            let character = text[endIndex]
            guard character.unicodeScalars.allSatisfy({ CharacterSet.punctuationCharacters.contains($0) }) else {
                break
            }
            endIndex = text.index(after: endIndex)
        }
        return endIndex
    }

    private static func commonPrefixTokenCount(in texts: [String]) -> Int {
        let tokenLists = texts.map { tokens(in: $0).map(\.normalized) }
        guard let first = tokenLists.first, !first.isEmpty else { return 0 }

        var count = 0
        while count < first.count {
            let token = first[count]
            guard tokenLists.allSatisfy({ count < $0.count && tokensAreEquivalent($0[count], token) }) else {
                break
            }
            count += 1
        }

        return count
    }

    private static func containsPathologicalRepetition(_ text: String) -> Bool {
        let normalizedTokens = tokens(in: text).map(\.normalized)
        guard normalizedTokens.count >= 12 else { return false }

        let maximumPhraseLength = min(12, normalizedTokens.count / 3)
        guard maximumPhraseLength >= 4 else { return false }

        for phraseLength in stride(from: maximumPhraseLength, through: 4, by: -1) {
            var index = 0
            while index + phraseLength * 3 <= normalizedTokens.count {
                let phrase = Array(normalizedTokens[index..<(index + phraseLength)])
                var repetitionCount = 1
                var nextIndex = index + phraseLength

                while nextIndex + phraseLength <= normalizedTokens.count {
                    let nextPhrase = Array(normalizedTokens[nextIndex..<(nextIndex + phraseLength)])
                    guard tokenSequencesMatch(phrase, nextPhrase) else {
                        break
                    }
                    repetitionCount += 1
                    nextIndex += phraseLength
                }

                if repetitionCount >= 3 {
                    return true
                }
                index += 1
            }
        }

        return false
    }

    private static func contextualAlignmentWords(from words: [StreamingAlignmentWord]) -> [ContextualAlignedWord] {
        guard !words.isEmpty else { return [] }
        return words.compactMap { word in
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !isWhisperSpecialTokenText(text) else { return nil }
            let units = alignmentUnits(in: text)
            let compactKey = compactAlphanumericKey(in: text)
            guard !text.isEmpty, !units.isEmpty, !compactKey.isEmpty, word.endTime >= word.startTime else {
                return nil
            }
            return ContextualAlignedWord(
                word: StreamingAlignmentWord(
                    text: text,
                    startTime: word.startTime,
                    endTime: word.endTime,
                    confidence: word.confidence
                ),
                normalizedUnits: units,
                compactKey: compactKey
            )
        }
    }

    private static func compactAlphanumericKey(in text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for character in text.lowercased() where character.isLetter || character.isNumber {
            result.append(character)
        }
        return result
    }

    private static func contextualWordUnits(from words: [ContextualAlignedWord]) -> [ContextualWordUnit] {
        var units: [ContextualWordUnit] = []
        for (wordIndex, word) in words.enumerated() {
            for (unitIndex, unit) in word.normalizedUnits.enumerated() {
                units.append(ContextualWordUnit(
                    value: unit,
                    wordIndex: wordIndex,
                    isWordEnd: unitIndex == word.normalizedUnits.count - 1
                ))
            }
        }
        return units
    }

    private static func joinedWordText(_ words: [String]) -> String {
        var result = ""
        for rawWord in words {
            let word = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty else { continue }

            if result.isEmpty {
                result = word
            } else if shouldAttachWithoutLeadingSpace(word) {
                result += word
            } else {
                result += " \(word)"
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func shouldAttachWithoutLeadingSpace(_ word: String) -> Bool {
        let lowercased = word.lowercased()
        if ["'s", "'re", "'m", "'ll", "'ve", "'d", "'t", "n't"].contains(lowercased) {
            return true
        }

        guard let first = word.unicodeScalars.first else { return false }
        return CharacterSet.punctuationCharacters.contains(first)
            && first != "'"
            && first != "\""
            && first != "("
            && first != "["
            && first != "{"
    }

    private static func isWhisperSpecialTokenText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("[_") && trimmed.hasSuffix("]")
    }

    private static func alignmentUnits(in text: String) -> [String] {
        tokens(in: text).flatMap { token in
            compoundTokenUnits(for: token.normalized) ?? [token.normalized]
        }
    }

    private static func compoundTokenUnits(for token: String) -> [String]? {
        switch token {
        case "backend":
            return ["back", "end"]
        case "frontend":
            return ["front", "end"]
        default:
            return nil
        }
    }

    private enum LocalAgreementFallbackPolicy {
        case none
        case shiftedWindowPrefix
        case shiftedWindowOrPreviousHypothesis
    }

    private struct ContextualWordAlignmentState {
        private let requiredIterations: Int
        private var previousUnconfirmedWords: [ContextualAlignedWord] = []
        private var hypotheses: [[ContextualAlignedWord]] = []
        private(set) var committedWordsInBuffer: [ContextualAlignedWord] = []
        private(set) var lastCommittedEndTime: TimeInterval?
        private var emittedWordsDiagnostic = false
        private var emittedTextFallbackDiagnostic = false

        init(policy: TranscriptCommitmentPolicy) {
            if case .localAgreement(let iterations) = policy {
                self.requiredIterations = max(2, iterations)
            } else {
                self.requiredIterations = 2
            }
        }

        var hasSeenWords: Bool {
            emittedWordsDiagnostic || !previousUnconfirmedWords.isEmpty || !committedWordsInBuffer.isEmpty
        }

        mutating func shouldEmitWordsDiagnostic() -> Bool {
            guard !emittedWordsDiagnostic else { return false }
            emittedWordsDiagnostic = true
            return true
        }

        mutating func shouldEmitTextFallbackDiagnostic() -> Bool {
            guard !emittedTextFallbackDiagnostic else { return false }
            emittedTextFallbackDiagnostic = true
            return true
        }

        mutating func accept(
            words: [ContextualAlignedWord],
            isFinal: Bool
        ) -> ContextualAlignmentUpdate {
            let frontierFiltered = wordsAfterCommittedFrontier(words)
            let candidateWords = frontierFiltered.words
            guard !candidateWords.isEmpty else {
                return ContextualAlignmentUpdate(
                    committedWords: [],
                    volatileWords: [],
                    frontierDroppedWordCount: frontierFiltered.droppedCount
                )
            }

            if isFinal {
                return acceptFinal(
                    candidateWords,
                    frontierDroppedWordCount: frontierFiltered.droppedCount
                )
            }

            hypotheses.append(candidateWords)
            if hypotheses.count > requiredIterations {
                hypotheses.removeFirst(hypotheses.count - requiredIterations)
            }

            guard hypotheses.count >= requiredIterations else {
                previousUnconfirmedWords = candidateWords
                return ContextualAlignmentUpdate(
                    committedWords: [],
                    volatileWords: candidateWords,
                    frontierDroppedWordCount: frontierFiltered.droppedCount
                )
            }

            let confirmedWordCount = Self.commonPrefixWordCount(in: hypotheses)
            if confirmedWordCount == 0,
               let previousHypothesis = hypotheses.dropLast().last {
                let expiredWords = Self.expiredPrefixBeforeWindowShift(
                    previous: previousHypothesis,
                    current: candidateWords
                )
                if !expiredWords.isEmpty {
                    recordCommittedWords(expiredWords)
                    previousUnconfirmedWords = candidateWords
                    hypotheses = [candidateWords]
                    return ContextualAlignmentUpdate(
                        committedWords: expiredWords,
                        volatileWords: candidateWords,
                        frontierDroppedWordCount: frontierFiltered.droppedCount
                    )
                }
            }

            let committedWords = Array(candidateWords.prefix(confirmedWordCount))
            let volatileWords = Array(candidateWords.dropFirst(confirmedWordCount))
            recordCommittedWords(committedWords)
            previousUnconfirmedWords = volatileWords
            hypotheses = volatileWords.isEmpty ? [] : [volatileWords]

            return ContextualAlignmentUpdate(
                committedWords: committedWords,
                volatileWords: volatileWords,
                frontierDroppedWordCount: frontierFiltered.droppedCount
            )
        }

        mutating func flushPending() -> [ContextualAlignedWord] {
            let pendingWords = previousUnconfirmedWords
            previousUnconfirmedWords = []
            hypotheses.removeAll(keepingCapacity: true)
            recordCommittedWords(pendingWords)
            return pendingWords
        }

        private mutating func acceptFinal(
            _ candidateWords: [ContextualAlignedWord],
            frontierDroppedWordCount: Int
        ) -> ContextualAlignmentUpdate {
            guard !previousUnconfirmedWords.isEmpty else {
                hypotheses.removeAll(keepingCapacity: true)
                return ContextualAlignmentUpdate(
                    committedWords: [],
                    volatileWords: [],
                    frontierDroppedWordCount: frontierDroppedWordCount
                )
            }

            let matched = Self.matchingPrefixWordCounts(
                previousUnconfirmedWords,
                candidateWords
            )
            let committedWords = Array(candidateWords.prefix(matched.right))
            let remainingPreviousWords = Array(previousUnconfirmedWords.dropFirst(matched.left))
            recordCommittedWords(committedWords)
            previousUnconfirmedWords = remainingPreviousWords
            hypotheses = remainingPreviousWords.isEmpty ? [] : [remainingPreviousWords]

            return ContextualAlignmentUpdate(
                committedWords: committedWords,
                volatileWords: [],
                frontierDroppedWordCount: frontierDroppedWordCount
            )
        }

        private func wordsAfterCommittedFrontier(
            _ words: [ContextualAlignedWord]
        ) -> (words: [ContextualAlignedWord], droppedCount: Int) {
            let timeFilteredWords: [ContextualAlignedWord]
            let timeDroppedCount: Int
            if let lastCommittedEndTime {
                let threshold = lastCommittedEndTime - 0.10
                timeFilteredWords = words.filter { $0.endTime > threshold }
                timeDroppedCount = words.count - timeFilteredWords.count
            } else {
                timeFilteredWords = words
                timeDroppedCount = 0
            }

            var remaining = timeFilteredWords
            var totalDropped = timeDroppedCount

            let committedPrefixWordCount = committedPrefixOverlapWordCount(in: remaining)
            if committedPrefixWordCount > 0 {
                remaining.removeFirst(committedPrefixWordCount)
                totalDropped += committedPrefixWordCount
            }

            // Guard against revised boundary words ("chap." -> "champ.", "H20" -> "H-20")
            // whose audio interval predominantly sits inside the already-committed region.
            var temporalOverlapDropped = 0
            while let first = remaining.first, overlapsCommittedFrontier(first) {
                remaining.removeFirst()
                temporalOverlapDropped += 1
            }
            totalDropped += temporalOverlapDropped

            if temporalOverlapDropped > 0 {
                let postTemporalOverlapCount = committedPrefixOverlapWordCount(in: remaining)
                if postTemporalOverlapCount > 0 {
                    remaining.removeFirst(postTemporalOverlapCount)
                    totalDropped += postTemporalOverlapCount
                }
            }

            return (remaining, totalDropped)
        }

        private func overlapsCommittedFrontier(_ word: ContextualAlignedWord) -> Bool {
            guard let lastCommittedEndTime else { return false }
            // Never drop a word that already appeared in `previousUnconfirmedWords`:
            // it is carrying forward across a window shift rather than re-transcribing
            // an already-committed word.
            if previousUnconfirmedWords.contains(where: { Self.wordsAreEquivalent($0, word) }) {
                return false
            }
            let wordStart = word.startTime
            let wordEnd = max(wordStart, word.endTime)
            guard wordStart < lastCommittedEndTime - 0.04 else { return false }

            let midpoint = (wordStart + wordEnd) * 0.5
            if midpoint <= lastCommittedEndTime - 0.02 {
                return true
            }

            let wordDuration = wordEnd - wordStart
            guard wordDuration > 0 else { return false }
            for committed in committedWordsInBuffer.suffix(8) {
                let committedStart = committed.startTime
                let committedEnd = max(committedStart, committed.endTime)
                let overlap = min(wordEnd, committedEnd) - max(wordStart, committedStart)
                if overlap > 0, overlap / wordDuration >= 0.55 {
                    return true
                }
            }
            return false
        }

        private func committedPrefixOverlapWordCount(in candidateWords: [ContextualAlignedWord]) -> Int {
            guard !committedWordsInBuffer.isEmpty, !candidateWords.isEmpty else {
                return 0
            }

            let maximumSuffixWordCount = min(committedWordsInBuffer.count, 40)
            for suffixWordCount in stride(from: maximumSuffixWordCount, through: 1, by: -1) {
                let committedSuffix = Array(committedWordsInBuffer.suffix(suffixWordCount))
                let matched = Self.matchingPrefixWordCounts(
                    committedSuffix,
                    candidateWords
                )
                if matched.left == committedSuffix.count {
                    return matched.right
                }
            }

            return 0
        }

        private mutating func recordCommittedWords(_ words: [ContextualAlignedWord]) {
            guard !words.isEmpty else { return }
            committedWordsInBuffer.append(contentsOf: words)
            if committedWordsInBuffer.count > 240 {
                committedWordsInBuffer.removeFirst(committedWordsInBuffer.count - 240)
            }
            lastCommittedEndTime = max(lastCommittedEndTime ?? 0, words.map(\.endTime).max() ?? 0)
        }

        private static func commonPrefixWordCount(in hypotheses: [[ContextualAlignedWord]]) -> Int {
            let nonEmptyHypotheses = hypotheses.filter { !$0.isEmpty }
            guard nonEmptyHypotheses.count == hypotheses.count,
                  hypotheses.count >= 2,
                  let latest = hypotheses.last,
                  !latest.isEmpty else {
                return 0
            }

            var bestWordCount = latest.count
            for earlier in hypotheses.dropLast() {
                let matched = matchingPrefixWordCounts(earlier, latest)
                bestWordCount = min(bestWordCount, matched.right)
                if bestWordCount == 0 {
                    return 0
                }
            }
            return bestWordCount
        }

        private static func matchingPrefixWordCounts(
            _ lhs: [ContextualAlignedWord],
            _ rhs: [ContextualAlignedWord]
        ) -> (left: Int, right: Int) {
            var leftIndex = 0
            var rightIndex = 0
            let maximumCompoundSpan = 3

            while leftIndex < lhs.count, rightIndex < rhs.count {
                if wordsAreEquivalent(lhs[leftIndex], rhs[rightIndex]) {
                    leftIndex += 1
                    rightIndex += 1
                    continue
                }

                // Match one fused word against 2–3 split words (e.g. "almost800" <-> ["almost", "$800"],
                // "H20" <-> ["H", "20"], "backend" <-> ["back", "end"], "non-US" <-> ["non", "U.S."]).
                let maxRightSpan = min(maximumCompoundSpan, rhs.count - rightIndex)
                var matchedCompound = false
                if maxRightSpan >= 2 {
                    var combinedRight = rhs[rightIndex].compactKey
                    for span in 2...maxRightSpan {
                        combinedRight += rhs[rightIndex + span - 1].compactKey
                        if SpeechChunkStreamingPipeline.tokensAreEquivalent(lhs[leftIndex].compactKey, combinedRight) {
                            leftIndex += 1
                            rightIndex += span
                            matchedCompound = true
                            break
                        }
                    }
                }
                if matchedCompound {
                    continue
                }

                let maxLeftSpan = min(maximumCompoundSpan, lhs.count - leftIndex)
                if maxLeftSpan >= 2 {
                    var combinedLeft = lhs[leftIndex].compactKey
                    for span in 2...maxLeftSpan {
                        combinedLeft += lhs[leftIndex + span - 1].compactKey
                        if SpeechChunkStreamingPipeline.tokensAreEquivalent(combinedLeft, rhs[rightIndex].compactKey) {
                            leftIndex += span
                            rightIndex += 1
                            matchedCompound = true
                            break
                        }
                    }
                }
                if matchedCompound {
                    continue
                }

                break
            }

            return (leftIndex, rightIndex)
        }

        private static func wordsAreEquivalent(
            _ lhs: ContextualAlignedWord,
            _ rhs: ContextualAlignedWord
        ) -> Bool {
            if SpeechChunkStreamingPipeline.tokensAreEquivalent(lhs.compactKey, rhs.compactKey) {
                return true
            }
            guard lhs.normalizedUnits.count == rhs.normalizedUnits.count else {
                return false
            }
            return zip(lhs.normalizedUnits, rhs.normalizedUnits).allSatisfy {
                SpeechChunkStreamingPipeline.tokensAreEquivalent($0.0, $0.1)
            }
        }

        private static func expiredPrefixBeforeWindowShift(
            previous: [ContextualAlignedWord],
            current: [ContextualAlignedWord]
        ) -> [ContextualAlignedWord] {
            let overlapWordCount = suffixPrefixOverlapWordCount(
                previous: previous,
                current: current
            )
            if overlapWordCount > 0, overlapWordCount < previous.count {
                return Array(previous.prefix(previous.count - overlapWordCount))
            }

            if let overlapStart = internalPrefixOverlapStart(previous: previous, current: current),
               overlapStart > 0 {
                return Array(previous.prefix(overlapStart))
            }

            guard let currentStartTime = current.first?.startTime,
                  let previousFirstStartTime = previous.first?.startTime,
                  currentStartTime > previousFirstStartTime + 0.25 else {
                return []
            }

            let threshold = currentStartTime - 0.10
            let expiredCount = previous.prefix { $0.endTime <= threshold }.count
            guard expiredCount > 0 else {
                return []
            }
            return Array(previous.prefix(expiredCount))
        }

        private static func suffixPrefixOverlapWordCount(
            previous: [ContextualAlignedWord],
            current: [ContextualAlignedWord]
        ) -> Int {
            let maximumOverlap = min(previous.count, current.count)
            guard maximumOverlap > 0 else { return 0 }

            for count in stride(from: maximumOverlap, through: 1, by: -1) {
                let previousSuffix = Array(previous.suffix(count))
                let matched = matchingPrefixWordCounts(previousSuffix, current)
                if matched.left == previousSuffix.count {
                    return count
                }
            }

            return 0
        }

        private static func internalPrefixOverlapStart(
            previous: [ContextualAlignedWord],
            current: [ContextualAlignedWord]
        ) -> Int? {
            let minimumOverlap = 2
            let maximumOverlap = min(previous.count, current.count, 12)
            guard maximumOverlap >= minimumOverlap, previous.count > minimumOverlap else {
                return nil
            }

            for count in stride(from: maximumOverlap, through: minimumOverlap, by: -1) {
                let currentPrefix = Array(current.prefix(count))
                let lastStart = previous.count - count
                guard lastStart >= 1 else { continue }

                for start in 1...lastStart {
                    let previousSlice = Array(previous[start..<(start + count)])
                    let matched = matchingPrefixWordCounts(previousSlice, currentPrefix)
                    if matched.left == previousSlice.count {
                        return start
                    }
                }
            }

            return nil
        }
    }

    private struct LocalAgreementState {
        private let requiredIterations: Int
        private let fallbackPolicy: LocalAgreementFallbackPolicy
        private var hypotheses: [String] = []
        private var pendingTimeRange: (startTime: TimeInterval, endTime: TimeInterval)?

        init(policy: TranscriptCommitmentPolicy, fallbackPolicy: LocalAgreementFallbackPolicy) {
            if case .localAgreement(let iterations) = policy {
                self.requiredIterations = max(2, iterations)
            } else {
                self.requiredIterations = 2
            }
            self.fallbackPolicy = fallbackPolicy
        }

        mutating func setPendingTimeRange(startTime: TimeInterval, endTime: TimeInterval) {
            pendingTimeRange = (startTime: startTime, endTime: max(startTime, endTime))
        }

        mutating func clearPendingTimeRange() {
            pendingTimeRange = nil
        }

        mutating func accept(hypothesis: String) -> (confirmedPrefix: String, unconfirmedText: String) {
            let trimmedHypothesis = hypothesis.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedHypothesis.isEmpty else {
                hypotheses.removeAll(keepingCapacity: true)
                pendingTimeRange = nil
                return ("", "")
            }

            hypotheses.append(trimmedHypothesis)
            if hypotheses.count > requiredIterations {
                hypotheses.removeFirst(hypotheses.count - requiredIterations)
            }

            guard hypotheses.count >= requiredIterations else {
                return ("", trimmedHypothesis)
            }

            let confirmedTokenCount = SpeechChunkStreamingPipeline.commonPrefixTokenCount(in: hypotheses)
            if fallbackPolicy != .none,
               confirmedTokenCount == 0,
               let previousHypothesis = hypotheses.dropLast().last {
                let expired = SpeechChunkStreamingPipeline.expiredPrefixBeforeWindowShift(
                    previous: previousHypothesis,
                    current: trimmedHypothesis
                )
                if !expired.prefix.isEmpty {
                    hypotheses = [trimmedHypothesis]
                    return (expired.prefix, trimmedHypothesis)
                }

                if fallbackPolicy == .shiftedWindowOrPreviousHypothesis {
                    let previous = previousHypothesis.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !previous.isEmpty {
                        hypotheses = [trimmedHypothesis]
                        return (previous, trimmedHypothesis)
                    }
                }
            }

            let split = SpeechChunkStreamingPipeline.splitConfirmedPrefix(
                in: trimmedHypothesis,
                tokenCount: confirmedTokenCount
            )
            hypotheses = split.remainder.isEmpty ? [] : [split.remainder]
            return (split.prefix, split.remainder)
        }

        mutating func flush(currentHypothesis: String) -> String {
            let pendingHypothesis = hypotheses.last ?? ""
            hypotheses.removeAll(keepingCapacity: true)
            pendingTimeRange = nil
            return SpeechChunkStreamingPipeline.mergeOverlappingText(
                pendingHypothesis,
                currentHypothesis
            )
        }

        mutating func flushConfirmed(
            currentHypothesis: String,
            clearWhenEmpty: Bool = true
        ) -> String {
            let trimmedHypotheses = (hypotheses + [currentHypothesis])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            guard trimmedHypotheses.count >= 2 else {
                if clearWhenEmpty {
                    hypotheses.removeAll(keepingCapacity: true)
                    pendingTimeRange = nil
                }
                return ""
            }

            let confirmedTokenCount = SpeechChunkStreamingPipeline.commonPrefixTokenCount(
                in: trimmedHypotheses
            )
            let split = SpeechChunkStreamingPipeline.splitConfirmedPrefix(
                in: trimmedHypotheses.last ?? "",
                tokenCount: confirmedTokenCount
            )
            if split.prefix.isEmpty {
                if clearWhenEmpty {
                    hypotheses.removeAll(keepingCapacity: true)
                    pendingTimeRange = nil
                }
                return ""
            }

            hypotheses.removeAll(keepingCapacity: true)
            pendingTimeRange = nil
            return split.prefix
        }

        mutating func flushPendingWithTimeRange() -> (
            text: String,
            timeRange: (startTime: TimeInterval, endTime: TimeInterval)?
        ) {
            let pendingHypothesis = hypotheses.last ?? ""
            let timeRange = pendingTimeRange
            hypotheses.removeAll(keepingCapacity: true)
            pendingTimeRange = nil
            return (pendingHypothesis, timeRange)
        }

        mutating func reset() {
            hypotheses.removeAll(keepingCapacity: true)
            pendingTimeRange = nil
        }
    }

    private static func expiredPrefixBeforeWindowShift(
        previous: String,
        current: String
    ) -> (prefix: String, remainder: String) {
        let previousTokens = tokens(in: previous)
        let currentTokens = tokens(in: current)
        let previousNormalized = previousTokens.map(\.normalized)
        let currentNormalized = currentTokens.map(\.normalized)
        let overlapTokenCount = suffixPrefixOverlapTokenCount(
            previousTokens: previousNormalized,
            currentTokens: currentNormalized
        )

        if overlapTokenCount > 0, overlapTokenCount < previousTokens.count {
            let expiredTokenCount = previousTokens.count - overlapTokenCount
            let split = splitConfirmedPrefix(in: previous, tokenCount: expiredTokenCount)
            return (split.prefix, current.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        if let overlapStart = internalPrefixOverlapStart(
            previousTokens: previousNormalized,
            currentTokens: currentNormalized
        ) {
            let split = splitConfirmedPrefix(in: previous, tokenCount: overlapStart)
            return (split.prefix, current.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        return ("", current.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func mergeOverlappingText(_ first: String, _ second: String) -> String {
        let first = first.trimmingCharacters(in: .whitespacesAndNewlines)
        let second = second.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !first.isEmpty else { return second }
        guard !second.isEmpty else { return first }

        let firstTokens = tokens(in: first)
        let secondTokens = tokens(in: second)
        let firstNormalized = firstTokens.map(\.normalized)
        let secondNormalized = secondTokens.map(\.normalized)

        if isPrefix(firstNormalized, of: secondNormalized) {
            return second
        }

        if isPrefix(secondNormalized, of: firstNormalized) {
            return first
        }

        let overlapTokenCount = suffixPrefixOverlapTokenCount(
            previousTokens: firstNormalized,
            currentTokens: secondNormalized
        )

        guard overlapTokenCount > 0 else {
            return "\(first) \(second)"
        }

        let secondRemainder = dropPrefixTokens(overlapTokenCount, from: second)
        guard !secondRemainder.isEmpty else { return first }
        return "\(first) \(secondRemainder)"
    }

    private static func isPrefix(_ prefix: [String], of tokens: [String]) -> Bool {
        guard !prefix.isEmpty, prefix.count <= tokens.count else { return false }
        return tokenSequencesMatch(Array(tokens.prefix(prefix.count)), prefix)
    }

    private static func suffixPrefixOverlapTokenCount(
        previousTokens: [String],
        currentTokens: [String]
    ) -> Int {
        let maximumOverlap = min(previousTokens.count, currentTokens.count)
        guard maximumOverlap > 0 else { return 0 }

        for count in stride(from: maximumOverlap, through: 1, by: -1) {
            if tokenSequencesMatch(Array(previousTokens.suffix(count)), Array(currentTokens.prefix(count))) {
                return count
            }
        }

        return 0
    }

    private static func internalPrefixOverlapStart(
        previousTokens: [String],
        currentTokens: [String]
    ) -> Int? {
        let minimumOverlap = 2
        let maximumOverlap = min(previousTokens.count, currentTokens.count, 12)
        guard maximumOverlap >= minimumOverlap, previousTokens.count > minimumOverlap else {
            return nil
        }

        for count in stride(from: maximumOverlap, through: minimumOverlap, by: -1) {
            let currentPrefix = Array(currentTokens.prefix(count))
            guard currentPrefix.count == count else { continue }

            let lastStart = previousTokens.count - count
            guard lastStart >= 1 else { continue }
            for start in 1...lastStart {
                let previousSlice = Array(previousTokens[start..<(start + count)])
                if tokenSequencesMatch(previousSlice, currentPrefix) {
                    return start
                }
            }
        }

        return nil
    }

    private static func dropPrefixTokens(_ count: Int, from text: String) -> String {
        let textTokens = tokens(in: text)
        guard count > 0, count <= textTokens.count else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let startIndex = textTokens[count - 1].range.upperBound
        return trimLeadingOverlapSeparators(String(text[startIndex...]))
    }

    private static func removeCommittedContextPrefix(
        in text: String,
        after committedSegments: [TranscriptSegment]
    ) -> (text: String, removedTokenCount: Int) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return ("", 0) }

        let committedText = committedSegments
            .map(\.text)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateTokens = tokens(in: text)
        let committedTokens = tokens(in: committedText)
        guard !candidateTokens.isEmpty, !committedTokens.isEmpty else {
            return (text, 0)
        }

        let candidateNormalizedTokens = candidateTokens.map(\.normalized)
        let committedNormalizedTokens = Array(committedTokens.suffix(160)).map(\.normalized)
        let removableTokenCount = max(
            removableContextPrefixTokenCount(
                candidateTokens: candidateNormalizedTokens,
                committedTokens: committedNormalizedTokens
            ),
            removableContextReplayTokenCount(
                candidateTokens: candidateNormalizedTokens,
                committedTokens: committedNormalizedTokens
            )
        )
        guard removableTokenCount > 0 else {
            return (text, 0)
        }

        let trimmedText = dropPrefixTokens(removableTokenCount, from: text)
        return (trimmedText, removableTokenCount)
    }

    private struct ContextPrefixMatch {
        var matchedTokenCount: Int
        var skippedCommittedTokenCount: Int
        var committedTrailingTokenCount: Int
    }

    private static func removableContextPrefixTokenCount(
        candidateTokens: [String],
        committedTokens: [String]
    ) -> Int {
        guard let firstCandidateToken = candidateTokens.first,
              !committedTokens.isEmpty else {
            return 0
        }

        let exactOverlapCount = suffixPrefixOverlapTokenCount(
            previousTokens: committedTokens,
            currentTokens: candidateTokens
        )
        let maximumCandidateTokenCount = min(candidateTokens.count, 80)
        var bestMatchCount = exactOverlapCount

        for startIndex in committedTokens.indices {
            guard tokensAreEquivalent(committedTokens[startIndex], firstCandidateToken) else {
                continue
            }

            let match = contextPrefixMatch(
                candidateTokens: candidateTokens,
                candidateStartIndex: 0,
                committedTokens: committedTokens,
                committedStartIndex: startIndex,
                maximumCandidateTokenCount: maximumCandidateTokenCount
            )
            guard isTailAnchoredContextPrefixMatch(match) else {
                continue
            }
            bestMatchCount = max(bestMatchCount, match.matchedTokenCount)
        }

        return bestMatchCount
    }

    private static func isTailAnchoredContextPrefixMatch(_ match: ContextPrefixMatch) -> Bool {
        // Only strip prefixes whose match reaches the committed tail (at most 2 revised/dropped
        // trailing words). Interior matches earlier in the 160-token history are legitimate
        // repeated phrases (e.g. a punchline repeating a 2-word phrase from earlier in a joke).
        guard match.committedTrailingTokenCount <= 2 else {
            return false
        }

        if match.committedTrailingTokenCount == 0 {
            if match.skippedCommittedTokenCount == 0 {
                return match.matchedTokenCount >= 1
            }
            return match.matchedTokenCount >= 3
                && match.skippedCommittedTokenCount <= match.matchedTokenCount * 2
        }

        let minimumMatched = 2 + match.committedTrailingTokenCount
        guard match.matchedTokenCount >= minimumMatched else {
            return false
        }
        if match.skippedCommittedTokenCount == 0 {
            return true
        }
        return match.matchedTokenCount >= 5
            && match.skippedCommittedTokenCount <= match.matchedTokenCount
    }

    private static func removableContextReplayTokenCount(
        candidateTokens: [String],
        committedTokens: [String]
    ) -> Int {
        guard candidateTokens.count >= 6, committedTokens.count >= 6 else {
            return 0
        }

        let maximumCandidateStartIndex = min(8, candidateTokens.count - 1)
        let maximumCandidateTokenCount = min(candidateTokens.count, 96)
        var bestRemovalTokenCount = 0

        for candidateStartIndex in 1...maximumCandidateStartIndex {
            for committedStartIndex in committedTokens.indices {
                guard tokensAreEquivalent(candidateTokens[candidateStartIndex], committedTokens[committedStartIndex]) else {
                    continue
                }

                let match = contextPrefixMatch(
                    candidateTokens: candidateTokens,
                    candidateStartIndex: candidateStartIndex,
                    committedTokens: committedTokens,
                    committedStartIndex: committedStartIndex,
                    maximumCandidateTokenCount: maximumCandidateTokenCount
                )
                guard match.matchedTokenCount >= 6,
                      match.committedTrailingTokenCount <= 2 else {
                    continue
                }

                bestRemovalTokenCount = max(
                    bestRemovalTokenCount,
                    candidateStartIndex + match.matchedTokenCount
                )
            }
        }

        return bestRemovalTokenCount
    }

    private static func contextPrefixMatch(
        candidateTokens: [String],
        candidateStartIndex: Int,
        committedTokens: [String],
        committedStartIndex: Int,
        maximumCandidateTokenCount: Int
    ) -> ContextPrefixMatch {
        var committedIndex = committedStartIndex
        var candidateIndex = candidateStartIndex
        var skippedCommittedTokenCount = 0
        var skippedBeforeLastMatch = 0
        var matchedTokenCount = 0
        var lastMatchedCommittedIndex: Int?

        while candidateIndex < maximumCandidateTokenCount,
              candidateIndex < candidateTokens.count,
              committedIndex < committedTokens.count {
            if tokensAreEquivalent(committedTokens[committedIndex], candidateTokens[candidateIndex]) {
                matchedTokenCount += 1
                lastMatchedCommittedIndex = committedIndex
                skippedBeforeLastMatch = skippedCommittedTokenCount
                candidateIndex += 1
                committedIndex += 1
                continue
            }

            skippedCommittedTokenCount += 1
            if skippedCommittedTokenCount > 12 {
                break
            }
            committedIndex += 1
        }

        let committedTrailingTokenCount: Int
        if let lastMatchedCommittedIndex {
            committedTrailingTokenCount = committedTokens.count - (lastMatchedCommittedIndex + 1)
        } else {
            committedTrailingTokenCount = committedTokens.count
        }

        return ContextPrefixMatch(
            matchedTokenCount: matchedTokenCount,
            skippedCommittedTokenCount: skippedBeforeLastMatch,
            committedTrailingTokenCount: committedTrailingTokenCount
        )
    }

    private static func estimateStartTime(
        afterRemovingPrefixTokenCount removedTokenCount: Int,
        from text: String,
        firstSegment: TranscriptSegment,
        lastSegment: TranscriptSegment
    ) -> TimeInterval {
        guard removedTokenCount > 0 else {
            return firstSegment.startTime
        }

        let totalTokenCount = tokens(in: text).count
        guard totalTokenCount > 0 else {
            return firstSegment.startTime
        }

        let duration = max(0, lastSegment.endTime - firstSegment.startTime)
        let ratio = min(1, Double(removedTokenCount) / Double(totalTokenCount))
        return min(lastSegment.endTime, firstSegment.startTime + duration * ratio)
    }

    private static func removeCommittedOverlap(
        from segment: TranscriptSegment,
        committedSegments: [TranscriptSegment],
        overlapDuration: TimeInterval
    ) -> TranscriptSegment? {
        guard overlapDuration > 0,
              let lastCommitted = committedSegments.last,
              segment.startTime <= lastCommitted.endTime + overlapDuration + 0.1
        else {
            return segment
        }

        let committedText = committedOverlapText(from: committedSegments)
        let trimResult = trimDuplicatePrefix(in: segment.text, after: committedText)
        guard trimResult.removedTokenCount > 0 else {
            return segment
        }

        let trimmedText = trimResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else {
            return nil
        }

        let trimmedWords: [TranscriptWord]
        if segment.words.count >= trimResult.removedTokenCount {
            trimmedWords = Array(segment.words.dropFirst(trimResult.removedTokenCount))
        } else {
            trimmedWords = []
        }

        let startTime = trimmedWords.first?.startTime ?? max(segment.startTime, lastCommitted.endTime)
        return TranscriptSegment(
            id: segment.id,
            text: trimmedText,
            startTime: startTime,
            endTime: max(startTime, segment.endTime),
            words: trimmedWords,
            speaker: segment.speaker,
            confidence: segment.confidence
        )
    }

    private static func committedOverlapText(from segments: [TranscriptSegment]) -> String {
        let maximumOverlapTokenCount = 12
        var collectedTexts: [String] = []
        var collectedTokenCount = 0

        for segment in segments.reversed() {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            let textTokens = tokens(in: text)
            guard !textTokens.isEmpty else { continue }

            let neededTokenCount = maximumOverlapTokenCount - collectedTokenCount
            if textTokens.count > neededTokenCount {
                let suffixStart = textTokens[textTokens.count - neededTokenCount].range.lowerBound
                collectedTexts.append(String(text[suffixStart...]).trimmingCharacters(in: .whitespacesAndNewlines))
                break
            }

            collectedTexts.append(text)
            collectedTokenCount += textTokens.count
            if collectedTokenCount >= maximumOverlapTokenCount { break }
        }

        return collectedTexts.reversed().joined(separator: " ")
    }

    private static func trimDuplicatePrefix(
        in text: String,
        after committedText: String
    ) -> (text: String, removedTokenCount: Int) {
        let committedTokens = tokens(in: committedText)
        let newTokens = tokens(in: text)
        guard !committedTokens.isEmpty, !newTokens.isEmpty else {
            return (text, 0)
        }

        let maximumOverlap = min(committedTokens.count, newTokens.count, 12)
        var duplicateTokenCount = 0
        for count in stride(from: maximumOverlap, through: 1, by: -1) {
            let committedSuffix = committedTokens.suffix(count).map(\.normalized)
            let newPrefix = newTokens.prefix(count).map(\.normalized)
            if tokenSequencesMatch(Array(committedSuffix), Array(newPrefix)) {
                duplicateTokenCount = count
                break
            }
        }

        guard duplicateTokenCount > 0 else {
            return (text, 0)
        }

        let cutIndex = newTokens[duplicateTokenCount - 1].range.upperBound
        let trimmed = trimLeadingOverlapSeparators(String(text[cutIndex...]))
        return (trimmed, duplicateTokenCount)
    }

    private static func trimLeadingOverlapSeparators(_ text: String) -> String {
        let separators = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        var startIndex = text.startIndex

        while startIndex < text.endIndex,
              text[startIndex].unicodeScalars.allSatisfy({ separators.contains($0) }) {
            startIndex = text.index(after: startIndex)
        }

        return String(text[startIndex...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func tokens(in text: String) -> [TranscriptTextToken] {
        var tokens: [TranscriptTextToken] = []
        var tokenStart: String.Index?

        for index in text.indices {
            let character = text[index]
            if character.isLetter || character.isNumber || character == "'" {
                if tokenStart == nil {
                    tokenStart = index
                }
            } else if let start = tokenStart {
                appendToken(from: start, to: index, in: text, tokens: &tokens)
                tokenStart = nil
            }
        }

        if let start = tokenStart {
            appendToken(from: start, to: text.endIndex, in: text, tokens: &tokens)
        }

        return collapseDottedInitialisms(tokens, in: text)
    }

    private static func collapseDottedInitialisms(
        _ rawTokens: [TranscriptTextToken],
        in text: String
    ) -> [TranscriptTextToken] {
        guard rawTokens.count >= 2 else { return rawTokens }
        var merged: [TranscriptTextToken] = []
        merged.reserveCapacity(rawTokens.count)

        var index = 0
        while index < rawTokens.count {
            let current = rawTokens[index]
            if current.normalized.count == 1,
               current.normalized.first?.isLetter == true {
                var endIndex = index
                var combined = current.normalized
                while endIndex + 1 < rawTokens.count {
                    let next = rawTokens[endIndex + 1]
                    let separator = text[rawTokens[endIndex].range.upperBound..<next.range.lowerBound]
                    if separator == ".",
                       next.normalized.count == 1,
                       next.normalized.first?.isLetter == true {
                        combined += next.normalized
                        endIndex += 1
                    } else {
                        break
                    }
                }
                if endIndex > index {
                    merged.append(TranscriptTextToken(
                        normalized: combined,
                        range: current.range.lowerBound..<rawTokens[endIndex].range.upperBound
                    ))
                    index = endIndex + 1
                    continue
                }
            }

            merged.append(current)
            index += 1
        }
        return merged
    }

    private static func appendToken(
        from start: String.Index,
        to end: String.Index,
        in text: String,
        tokens: inout [TranscriptTextToken]
    ) {
        let value = String(text[start..<end])
        tokens.append(TranscriptTextToken(
            normalized: value.lowercased(),
            range: start..<end
        ))
    }

    private static func tokenSequencesMatch(_ lhs: [String], _ rhs: [String]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { tokensAreEquivalent($0.0, $0.1) }
    }

    private static func tokensAreEquivalent(_ lhs: String, _ rhs: String) -> Bool {
        guard lhs != rhs else { return true }
        return !normalizedTokenAlternates(lhs).isDisjoint(with: normalizedTokenAlternates(rhs))
    }

    private static func normalizedTokenAlternates(_ token: String) -> Set<String> {
        var alternates: Set<String> = [token]
        if let numberAlternate = numberTokenAlternate(for: token) {
            alternates.insert(numberAlternate)
        }
        if token.count > 4, token.hasSuffix("'s") {
            alternates.insert(String(token.dropLast(2)))
        }
        if token.count > 5, token.hasSuffix("ies") {
            alternates.insert(String(token.dropLast(3)) + "y")
        }
        if token.count > 4,
           token.hasSuffix("s"),
           !token.hasSuffix("ss"),
           !token.hasSuffix("is"),
           !token.hasSuffix("us") {
            alternates.insert(String(token.dropLast()))
        }
        return alternates
    }

    private static func numberTokenAlternate(for token: String) -> String? {
        let numberWords: [String: String] = [
            "zero": "0",
            "one": "1",
            "two": "2",
            "three": "3",
            "four": "4",
            "five": "5",
            "six": "6",
            "seven": "7",
            "eight": "8",
            "nine": "9",
            "ten": "10",
            "eleven": "11",
            "twelve": "12",
            "thirteen": "13",
            "fourteen": "14",
            "fifteen": "15",
            "sixteen": "16",
            "seventeen": "17",
            "eighteen": "18",
            "nineteen": "19",
            "twenty": "20",
            "thirty": "30",
            "forty": "40",
            "fifty": "50",
            "sixty": "60",
            "seventy": "70",
            "eighty": "80",
            "ninety": "90"
        ]
        if let digit = numberWords[token] {
            return digit
        }
        return numberWords.first(where: { $0.value == token })?.key
    }

    private static func offset(_ segment: TranscriptSegment, by offset: TimeInterval) -> TranscriptSegment {
        TranscriptSegment(
            id: segment.id,
            text: segment.text,
            startTime: segment.startTime + offset,
            endTime: segment.endTime + offset,
            words: segment.words.map { word in
                TranscriptWord(
                    id: word.id,
                    text: word.text,
                    startTime: word.startTime + offset,
                    endTime: word.endTime + offset,
                    confidence: word.confidence
                )
            },
            speaker: segment.speaker,
            confidence: segment.confidence
        )
    }

    private static func offset(_ word: StreamingAlignmentWord, by offset: TimeInterval) -> StreamingAlignmentWord {
        StreamingAlignmentWord(
            text: word.text,
            startTime: word.startTime + offset,
            endTime: word.endTime + offset,
            confidence: word.confidence
        )
    }
}

private struct TranscriptTextToken {
    var normalized: String
    var range: Range<String.Index>
}

private struct StaleReplayAnalysis {
    var overlapRatio: Double
    var matchedTokenCount: Int
    var candidateTokenCount: Int
    var trailingUnmatchedTokenCount: Int
}

private struct ContextualAlignedWord: Sendable {
    var word: SpeechChunkStreamingPipeline.StreamingAlignmentWord
    var normalizedUnits: [String]
    var compactKey: String

    var text: String {
        word.text
    }

    var startTime: TimeInterval {
        word.startTime
    }

    var endTime: TimeInterval {
        word.endTime
    }
}

private struct ContextualAlignmentUpdate: Sendable {
    var committedWords: [ContextualAlignedWord]
    var volatileWords: [ContextualAlignedWord]
    var frontierDroppedWordCount: Int
}

private struct ContextualWordUnit {
    var value: String
    var wordIndex: Int
    var isWordEnd: Bool
}

private actor ContextualCommittedFrontier {
    private var value: TimeInterval?

    func update(_ endTime: TimeInterval?) {
        guard let endTime else { return }
        value = max(value ?? endTime, endTime)
    }

    func endTime() -> TimeInterval? {
        value
    }
}

private enum QueuedTranscriptionWork: Sendable {
    case transcribe(SpeechAudioChunk)
    case transcribeAndFlush(SpeechAudioChunk, time: TimeInterval)
    case flushPending(time: TimeInterval)
}

private actor CoalescingTranscriptionQueue {
    private var durableWork: [QueuedTranscriptionWork] = []
    private var latestNonFinal: SpeechAudioChunk?
    private var isFinished = false
    private var failure: Error?
    private var waiter: CheckedContinuation<Void, Never>?

    func enqueue(_ chunk: SpeechAudioChunk) {
        if chunk.isFinal {
            latestNonFinal = nil
            durableWork.append(.transcribe(chunk))
        } else {
            latestNonFinal = chunk
        }
        resumeWaiter()
    }

    func enqueueFlushPending(time: TimeInterval) {
        if let latestNonFinal {
            self.latestNonFinal = nil
            durableWork.append(.transcribeAndFlush(latestNonFinal, time: time))
        } else {
            durableWork.append(.flushPending(time: time))
        }
        resumeWaiter()
    }

    func finish() {
        isFinished = true
        resumeWaiter()
    }

    func fail(_ error: Error) {
        failure = error
        isFinished = true
        durableWork.removeAll(keepingCapacity: true)
        latestNonFinal = nil
        resumeWaiter()
    }

    func next() async throws -> QueuedTranscriptionWork? {
        while true {
            if let failure {
                throw failure
            }
            if !durableWork.isEmpty {
                return durableWork.removeFirst()
            }
            if let latestNonFinal {
                self.latestNonFinal = nil
                return .transcribe(latestNonFinal)
            }
            if isFinished {
                return nil
            }

            await withCheckedContinuation { continuation in
                waiter = continuation
            }
        }
    }

    private func resumeWaiter() {
        let waiter = waiter
        self.waiter = nil
        waiter?.resume()
    }
}

private extension Double {
    var formattedStreamingDebug: String {
        String(format: "%.3f", self)
    }
}
