import Foundation

/// Non-destructive mapping of diarized `SpeakerID`s to user-assigned display names
/// and "same person" speaker aliases/merges.
///
/// Underlying diarization and ASR pipelines continue emitting their native
/// `SpeakerID`s (`speaker_0`, `speaker_1`, `recovery_1_speaker_0`, etc.), while
/// UI rendering, clipboard copy, and transcript exports resolve every speaker
/// through `SpeakerIdentityMap` in real time. Every rename and merge is fully
/// reversible without restarting transcription.
public struct SpeakerIdentityMap: Codable, Hashable, Sendable {
    /// Custom display names keyed by canonical `SpeakerID`.
    public private(set) var displayNames: [SpeakerID: String]

    /// "Same person" aliases mapping a source `SpeakerID` to a canonical target `SpeakerID`.
    public private(set) var aliases: [SpeakerID: SpeakerID]

    public init(
        displayNames: [SpeakerID: String] = [:],
        aliases: [SpeakerID: SpeakerID] = [:]
    ) {
        self.displayNames = [:]
        self.aliases = [:]
        for (source, target) in aliases {
            merge(source, into: target)
        }
        for (id, name) in displayNames {
            setDisplayName(name, for: id)
        }
    }

    public var isEmpty: Bool {
        displayNames.isEmpty && aliases.isEmpty
    }

    /// Resolves `id` through any active aliases to its canonical `SpeakerID`.
    /// Safe against cycles.
    public func canonicalID(for id: SpeakerID) -> SpeakerID {
        var current = id
        var visited = Set<SpeakerID>([id])
        while let next = aliases[current] {
            guard visited.insert(next).inserted else {
                break
            }
            current = next
        }
        return current
    }

    /// Returns the user-assigned display name for `id` (following any alias), or `nil` if unnamed.
    public func customDisplayName(for id: SpeakerID) -> String? {
        displayNames[canonicalID(for: id)]
    }

    /// Returns the user-assigned display name if set, otherwise `fallback(canonicalID)`.
    public func displayName(
        for id: SpeakerID,
        fallback: (SpeakerID) -> String = SpeakerIdentityMap.defaultDisplayName(for:)
    ) -> String {
        let canonical = canonicalID(for: id)
        if let custom = displayNames[canonical], !custom.isEmpty {
            return custom
        }
        return fallback(canonical)
    }

    /// Sets or clears a custom display name for `id` (applied to its canonical `SpeakerID`).
    /// Passing `nil` or a whitespace-only string reverts to the default speaker label.
    public mutating func setDisplayName(_ name: String?, for id: SpeakerID) {
        let canonical = canonicalID(for: id)
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            displayNames.removeValue(forKey: canonical)
            return
        }
        displayNames[canonical] = trimmed
    }

    /// Aliases `source` (and anything previously merged into `source`) onto `target`'s canonical speaker.
    /// If `target` has no custom name yet and `source` did, `target` inherits `source`'s custom name.
    public mutating func merge(_ source: SpeakerID, into target: SpeakerID) {
        let resolvedSource = canonicalID(for: source)
        let resolvedTarget = canonicalID(for: target)
        guard resolvedSource != resolvedTarget else { return }

        aliases[resolvedSource] = resolvedTarget
        // Compress any existing chains pointing at `resolvedSource`.
        for (key, value) in aliases where value == resolvedSource {
            if key == resolvedTarget {
                aliases.removeValue(forKey: key)
            } else {
                aliases[key] = resolvedTarget
            }
        }

        if let sourceName = displayNames.removeValue(forKey: resolvedSource),
           displayNames[resolvedTarget] == nil {
            displayNames[resolvedTarget] = sourceName
        }
    }

    /// Detaches an aliased `source` ID back into its own independent speaker.
    public mutating func unmerge(_ source: SpeakerID) {
        aliases.removeValue(forKey: source)
    }

    /// Returns all raw `SpeakerID`s currently merged into `id`'s canonical speaker.
    public func mergedSourceIDs(for id: SpeakerID) -> [SpeakerID] {
        let canonical = canonicalID(for: id)
        return aliases
            .compactMap { source, target in
                target == canonical && source != canonical ? source : nil
            }
            .sorted { $0.rawValue.localizedStandardCompare($1.rawValue) == .orderedAscending }
    }

    /// Returns the ordered list of canonical `SpeakerID`s represented by `rawSpeakerIDs`.
    public func canonicalSpeakerIDs(from rawSpeakerIDs: [SpeakerID]) -> [SpeakerID] {
        var result: [SpeakerID] = []
        var seen = Set<SpeakerID>()
        for rawID in rawSpeakerIDs {
            let canonical = canonicalID(for: rawID)
            if seen.insert(canonical).inserted {
                result.append(canonical)
            }
        }
        return result
    }

    /// Clears custom naming for `id` (and detaches `id` if it was aliased).
    public mutating func reset(for id: SpeakerID) {
        if aliases.removeValue(forKey: id) != nil {
            return
        }
        displayNames.removeValue(forKey: id)
    }

    public mutating func resetAll() {
        displayNames.removeAll()
        aliases.removeAll()
    }

    public static func defaultDisplayName(for speaker: SpeakerID) -> String {
        let parts = speaker.rawValue.split(separator: "_")
        if parts.count >= 4,
           parts[0] == "recovery",
           parts[2] == "speaker",
           let index = parts.last {
            return "Speaker \(index) (recovery \(parts[1]))"
        }
        if parts.count >= 2,
           parts[0] == "speaker",
           let index = parts.last {
            return "Speaker \(index)"
        }
        return speaker.rawValue
    }

    // MARK: - Domain Model Application

    public func applying(to transcript: Transcript) -> Transcript {
        guard !aliases.isEmpty else { return transcript }
        var updated = transcript
        updated.segments = transcript.segments.map { segment in
            var copy = segment
            if let speaker = segment.speaker {
                copy.speaker = canonicalID(for: speaker)
            }
            if !segment.words.isEmpty {
                copy.words = segment.words.map { word in
                    var wordCopy = word
                    if let speaker = word.speaker {
                        wordCopy.speaker = canonicalID(for: speaker)
                    }
                    return wordCopy
                }
            }
            return copy
        }
        return updated
    }

    public func applying(to diarization: DiarizationResult) -> DiarizationResult {
        guard !isEmpty else { return diarization }

        let remappedTurns = diarization.turns.map { turn in
            var copy = turn
            copy.speaker = canonicalID(for: turn.speaker)
            return copy
        }
        let remappedExclusiveTurns = diarization.exclusiveTurns.map { turn in
            var copy = turn
            copy.speaker = canonicalID(for: turn.speaker)
            return copy
        }
        let remappedEmbeddings = diarization.speakerVoiceEmbeddings.map { embedding in
            var copy = embedding
            copy.speaker = canonicalID(for: embedding.speaker)
            return copy
        }

        let mergedSpeakers = resolvedSpeakers(
            existing: diarization.speakers,
            referencedIDs: remappedTurns.map(\.speaker) + remappedExclusiveTurns.map(\.speaker)
        )

        return DiarizationResult(
            turns: remappedTurns,
            exclusiveTurns: remappedExclusiveTurns,
            speakers: mergedSpeakers,
            speakerVoiceEmbeddings: remappedEmbeddings,
            duration: diarization.duration,
            backend: diarization.backend,
            diagnostics: diarization.diagnostics
        )
    }

    public func applying(to analysisResult: SpeechAnalysisResult) -> SpeechAnalysisResult {
        guard !isEmpty else { return analysisResult }
        var updated = analysisResult
        if let transcript = analysisResult.transcript {
            updated.transcript = applying(to: transcript)
        }
        if let diarization = analysisResult.diarization {
            updated.diarization = applying(to: diarization)
        }
        if let attributed = analysisResult.speakerAttributedTranscript {
            updated.speakerAttributedTranscript = applying(to: attributed)
        }
        return updated
    }

    public func applying(to source: TranscriptExportSource) -> TranscriptExportSource {
        guard !isEmpty else { return source }
        let remappedTranscript = applying(to: source.transcript)
        let remappedDiarization = source.diarization.map { applying(to: $0) }

        var referencedIDs: [SpeakerID] = []
        for segment in remappedTranscript.segments {
            if let speaker = segment.speaker {
                referencedIDs.append(speaker)
            }
            for word in segment.words {
                if let speaker = word.speaker {
                    referencedIDs.append(speaker)
                }
            }
        }
        if let remappedDiarization {
            referencedIDs.append(contentsOf: remappedDiarization.turns.map(\.speaker))
            referencedIDs.append(contentsOf: remappedDiarization.exclusiveTurns.map(\.speaker))
        }

        let speakers = resolvedSpeakers(
            existing: source.speakers + (remappedDiarization?.speakers ?? []),
            referencedIDs: referencedIDs
        )

        return TranscriptExportSource(
            transcript: remappedTranscript,
            diarization: remappedDiarization,
            speakers: speakers,
            title: source.title,
            sourceFileName: source.sourceFileName,
            generatedAt: source.generatedAt
        )
    }

    private func resolvedSpeakers(
        existing: [Speaker],
        referencedIDs: [SpeakerID]
    ) -> [Speaker] {
        var order: [SpeakerID] = []
        var byCanonical: [SpeakerID: Speaker] = [:]

        func register(_ speaker: Speaker) {
            let canonical = canonicalID(for: speaker.id)
            if var current = byCanonical[canonical] {
                if current.confidence == nil {
                    current.confidence = speaker.confidence
                }
                if current.displayName == nil {
                    current.displayName = speaker.displayName
                }
                for (key, value) in speaker.metadata where current.metadata[key] == nil {
                    current.metadata[key] = value
                }
                byCanonical[canonical] = current
            } else {
                order.append(canonical)
                byCanonical[canonical] = Speaker(
                    id: canonical,
                    displayName: speaker.displayName,
                    confidence: speaker.confidence,
                    metadata: speaker.metadata
                )
            }
        }

        for speaker in existing {
            register(speaker)
        }
        for rawID in referencedIDs {
            let canonical = canonicalID(for: rawID)
            if byCanonical[canonical] == nil {
                order.append(canonical)
                byCanonical[canonical] = Speaker(id: canonical)
            }
        }

        return order.compactMap { canonical in
            guard var speaker = byCanonical[canonical] else { return nil }
            if let custom = displayNames[canonical] {
                speaker.displayName = custom
            }
            return speaker
        }
    }
}

public extension Transcript {
    func applying(_ identityMap: SpeakerIdentityMap) -> Transcript {
        identityMap.applying(to: self)
    }
}

public extension DiarizationResult {
    func applying(_ identityMap: SpeakerIdentityMap) -> DiarizationResult {
        identityMap.applying(to: self)
    }
}

public extension SpeechAnalysisResult {
    func applying(_ identityMap: SpeakerIdentityMap) -> SpeechAnalysisResult {
        identityMap.applying(to: self)
    }
}

public extension TranscriptExportSource {
    func applying(_ identityMap: SpeakerIdentityMap) -> TranscriptExportSource {
        identityMap.applying(to: self)
    }
}
