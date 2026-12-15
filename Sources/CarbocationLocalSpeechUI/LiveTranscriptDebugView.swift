import CarbocationLocalSpeech
import SwiftUI

#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

public struct LiveTranscriptTurn: Identifiable, Equatable, Sendable {
    public var id: String
    public var speaker: SpeakerID?
    public var speakerLabel: String?
    public var text: String
    public var startTime: TimeInterval
    public var endTime: TimeInterval

    public init(
        id: String,
        speaker: SpeakerID?,
        speakerLabel: String?,
        text: String,
        startTime: TimeInterval,
        endTime: TimeInterval
    ) {
        self.id = id
        self.speaker = speaker
        self.speakerLabel = speakerLabel
        self.text = text
        self.startTime = startTime
        self.endTime = endTime
    }

    public static func turns(from segments: [TranscriptSegment]) -> [LiveTranscriptTurn] {
        let nonEmpty = segments.compactMap { segment -> (segment: TranscriptSegment, text: String)? in
            let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return (segment, trimmed)
        }
        guard !nonEmpty.isEmpty else { return [] }

        let hasAnySpeaker = nonEmpty.contains { $0.segment.speaker != nil }
        var resolvedSpeakers: [SpeakerID?] = nonEmpty.map(\.segment.speaker)

        if hasAnySpeaker {
            // 1. Standalone punctuation segments never belong to a separate speaker block.
            for index in nonEmpty.indices where resolvedSpeakers[index] == nil && isAttachingPunctuation(nonEmpty[index].text) {
                if index > 0, let prev = resolvedSpeakers[index - 1] {
                    resolvedSpeakers[index] = prev
                } else if let next = nextKnownSpeaker(after: index, in: nonEmpty, maxSkippedChars: .max) {
                    resolvedSpeakers[index] = next
                }
            }

            // 2. Absorb short contiguous leading unattributed fragments right before the first
            // attributed speaker (e.g. "All" at 0:02 immediately before "right,..." at 0:02).
            if let firstAttributedIndex = resolvedSpeakers.firstIndex(where: { $0 != nil }),
               firstAttributedIndex > 0,
               let firstSpeaker = resolvedSpeakers[firstAttributedIndex] {
                var absorbedChars = 0
                var cursor = firstAttributedIndex - 1
                while cursor >= 0, resolvedSpeakers[cursor] == nil {
                    let gap = max(0, nonEmpty[cursor + 1].segment.startTime - nonEmpty[cursor].segment.endTime)
                    let nextChars = absorbedChars + nonEmpty[cursor].text.count
                    guard gap <= 1.5, nextChars <= 80 else { break }
                    resolvedSpeakers[cursor] = firstSpeaker
                    absorbedChars = nextChars
                    cursor -= 1
                }
            }

            // 3. Bridge transient interior unattributed gaps sandwiched between identical speakers
            // so diarization hesitations never split a speaker's paragraph.
            if nonEmpty.count >= 3 {
                for index in 1..<(nonEmpty.count - 1) where resolvedSpeakers[index] == nil {
                    let item = nonEmpty[index]
                    let duration = max(0, item.segment.endTime - item.segment.startTime)
                    guard item.text.count <= 120, duration <= 4.0 else { continue }
                    if let previousSpeaker = resolvedSpeakers[index - 1],
                       let nextSpeaker = nextKnownSpeaker(after: index, in: nonEmpty, maxSkippedChars: 120),
                       previousSpeaker == nextSpeaker {
                        resolvedSpeakers[index] = previousSpeaker
                    }
                }
            }

            // 4. Keep trailing unattributed segments at the live frontier attached to the active
            // speaker instead of flashing a temporary "Unattributed" header block that disappears
            // a second later when streaming diarization catches up.
            if let lastAttributedIndex = resolvedSpeakers.lastIndex(where: { $0 != nil }),
               lastAttributedIndex < resolvedSpeakers.count - 1,
               let lastSpeaker = resolvedSpeakers[lastAttributedIndex] {
                for index in (lastAttributedIndex + 1)..<resolvedSpeakers.count where resolvedSpeakers[index] == nil {
                    resolvedSpeakers[index] = lastSpeaker
                }
            }
        }

        var result: [LiveTranscriptTurn] = []
        for (index, item) in nonEmpty.enumerated() {
            let speaker = resolvedSpeakers[index]
            let label = speaker.map(Self.displayName(for:))
            if var last = result.last,
               last.speaker == speaker || isAttachingPunctuation(item.text) {
                last.text = Self.appendTurnText(item.text, to: last.text)
                last.endTime = max(last.endTime, item.segment.endTime)
                result[result.count - 1] = last
            } else {
                result.append(LiveTranscriptTurn(
                    id: "turn-\(result.count)",
                    speaker: speaker,
                    speakerLabel: label,
                    text: item.text,
                    startTime: item.segment.startTime,
                    endTime: max(item.segment.startTime, item.segment.endTime)
                ))
            }
        }
        return result
    }

    public static func formattedTranscript(from turns: [LiveTranscriptTurn], volatileText: String = "") -> String {
        let hasSpeakers = turns.contains { $0.speaker != nil }
        var blocks: [String] = []
        for turn in turns {
            let trimmed = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if hasSpeakers {
                let header = turn.speakerLabel ?? "Unattributed"
                blocks.append("\(header):\n\(trimmed)")
            } else {
                blocks.append(trimmed)
            }
        }

        let trimmedVolatile = volatileText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedVolatile.isEmpty {
            blocks.append(trimmedVolatile)
        }

        return blocks.joined(separator: hasSpeakers ? "\n\n" : "\n")
    }

    /// Applies user-assigned speaker display names and "same person" aliases/merges
    /// non-destructively, coalescing adjacent turns that now resolve to the same speaker.
    public static func applying(
        _ identityMap: SpeakerIdentityMap,
        to turns: [LiveTranscriptTurn]
    ) -> [LiveTranscriptTurn] {
        guard !identityMap.isEmpty else { return turns }
        var mapped: [LiveTranscriptTurn] = []
        mapped.reserveCapacity(turns.count)

        for turn in turns {
            let canonicalSpeaker = turn.speaker.map { identityMap.canonicalID(for: $0) }
            let resolvedLabel = canonicalSpeaker.map { identityMap.displayName(for: $0) }
            if var last = mapped.last,
               let canonicalSpeaker,
               last.speaker == canonicalSpeaker {
                last.text = Self.appendTurnText(turn.text, to: last.text)
                last.endTime = max(last.endTime, turn.endTime)
                last.speakerLabel = resolvedLabel
                mapped[mapped.count - 1] = last
            } else {
                mapped.append(LiveTranscriptTurn(
                    id: turn.id,
                    speaker: canonicalSpeaker,
                    speakerLabel: resolvedLabel,
                    text: turn.text,
                    startTime: turn.startTime,
                    endTime: turn.endTime
                ))
            }
        }
        return mapped
    }

    /// Returns the ordered list of unique attributed `SpeakerID`s appearing in `turns`.
    public static func detectedSpeakerIDs(in turns: [LiveTranscriptTurn]) -> [SpeakerID] {
        var result: [SpeakerID] = []
        var seen = Set<SpeakerID>()
        for turn in turns {
            guard let speaker = turn.speaker else { continue }
            if seen.insert(speaker).inserted {
                result.append(speaker)
            }
        }
        return result
    }

    internal static func isAttachingPunctuation(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let allowed = CharacterSet(charactersIn: ".,?!;:…)]}”’")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    internal static func appendTurnText(_ addition: String, to existing: String) -> String {
        let trimmed = addition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return existing }
        guard !existing.isEmpty else { return trimmed }
        if isAttachingPunctuation(trimmed) {
            if existing.hasSuffix(trimmed) {
                return existing
            }
            return existing + trimmed
        }
        return existing + " " + trimmed
    }

    private static func nextKnownSpeaker(
        after index: Int,
        in items: [(segment: TranscriptSegment, text: String)],
        maxSkippedChars: Int
    ) -> SpeakerID? {
        var cursor = index + 1
        var skippedChars = 0
        while cursor < items.count {
            if let speaker = items[cursor].segment.speaker {
                return speaker
            }
            skippedChars += items[cursor].text.count
            if skippedChars > maxSkippedChars {
                return nil
            }
            cursor += 1
        }
        return nil
    }

    public static func displayName(for speaker: SpeakerID) -> String {
        SpeakerIdentityMap.defaultDisplayName(for: speaker)
    }

    public static func speakerAccentColor(for speaker: SpeakerID?) -> Color {
        guard let speaker else { return .secondary }
        let palette: [Color] = [
            .blue,
            .teal,
            .indigo,
            .orange,
            .purple,
            .pink,
            .mint,
            .brown
        ]
        if let lastPart = speaker.rawValue.split(separator: "_").last,
           let numericIndex = Int(lastPart) {
            return palette[abs(numericIndex) % palette.count]
        }
        let hash = speaker.rawValue.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return palette[abs(hash) % palette.count]
    }

    public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}

public struct SpeakerTranscriptTurnsView: View {
    public var turns: [LiveTranscriptTurn]
    public var volatileText: String
    public var volatileHasAttributedSpeaker: Bool
    public var emptyStateMessage: String
    public var emptyStateDetail: String?
    public var highlightedSpeaker: SpeakerID?
    public var onSelectSpeaker: ((SpeakerID) -> Void)?

    public init(
        turns: [LiveTranscriptTurn],
        volatileText: String = "",
        volatileHasAttributedSpeaker: Bool = false,
        emptyStateMessage: String = "Waiting for speech...",
        emptyStateDetail: String? = nil,
        highlightedSpeaker: SpeakerID? = nil,
        onSelectSpeaker: ((SpeakerID) -> Void)? = nil
    ) {
        self.turns = turns
        self.volatileText = volatileText
        self.volatileHasAttributedSpeaker = volatileHasAttributedSpeaker
        self.emptyStateMessage = emptyStateMessage
        self.emptyStateDetail = emptyStateDetail
        self.highlightedSpeaker = highlightedSpeaker
        self.onSelectSpeaker = onSelectSpeaker
    }

    private var showsSpeakerBadges: Bool {
        turns.contains { $0.speaker != nil }
    }

    public var body: some View {
        if turns.isEmpty && volatileText.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "waveform")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(emptyStateMessage)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if let emptyStateDetail, !emptyStateDetail.isEmpty {
                    Text(emptyStateDetail)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 28)
            .padding(.bottom, 16)
        } else {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(turns) { turn in
                    turnRow(turn)
                        .id(turn.id)
                }

                if !volatileText.isEmpty {
                    volatileRow
                        .id("volatile-tail")
                }
            }
            .transaction { $0.animation = nil }
            .frame(maxWidth: 780, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func turnRow(_ turn: LiveTranscriptTurn) -> some View {
        let accent = LiveTranscriptTurn.speakerAccentColor(for: turn.speaker)
        let isHighlighted = turn.speaker != nil && turn.speaker == highlightedSpeaker
        return VStack(alignment: .leading, spacing: 4) {
            if showsSpeakerBadges {
                HStack(spacing: 8) {
                    if let speaker = turn.speaker, let onSelectSpeaker {
                        Button {
                            onSelectSpeaker(speaker)
                        } label: {
                            speakerBadgePill(
                                label: turn.speakerLabel ?? "Unattributed",
                                accent: accent,
                                isAttributed: true,
                                isInteractive: true,
                                isHighlighted: isHighlighted
                            )
                        }
                        .buttonStyle(.plain)
                        .help("Click to rename or merge speaker")
                    } else {
                        speakerBadgePill(
                            label: turn.speakerLabel ?? "Unattributed",
                            accent: accent,
                            isAttributed: turn.speaker != nil,
                            isInteractive: false,
                            isHighlighted: false
                        )
                    }

                    Text(LiveTranscriptTurn.formatTimestamp(turn.startTime))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            Text(turn.text)
                .font(.system(size: 15, weight: .regular))
                .lineSpacing(5)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
    }

    private func speakerBadgePill(
        label: String,
        accent: Color,
        isAttributed: Bool,
        isInteractive: Bool,
        isHighlighted: Bool
    ) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(accent)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isAttributed ? accent : .secondary)
            if isInteractive {
                Image(systemName: "pencil")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(accent.opacity(isHighlighted ? 0.95 : 0.55))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(accent.opacity(isHighlighted ? 0.22 : (isAttributed ? 0.12 : 0.08)))
        .clipShape(Capsule())
        .overlay {
            if isHighlighted {
                Capsule()
                    .stroke(accent.opacity(0.65), lineWidth: 1)
            }
        }
    }

    private var volatileRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "waveform")
                .font(.caption)
                .foregroundStyle(Color.accentColor)

            Text(volatileText)
                .font(.system(size: 15, weight: .regular))
                .lineSpacing(5)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

public struct LiveTranscriptDebugView: View {
    public var events: [TranscriptEvent]
    private var eventDescriptions: [String]?
    private var totalEventDescriptionCount: Int?
    private var copyAllEventDescriptions: (() -> Void)?
    private var copyTranscriptAction: (() -> Void)?
    private var clearTranscriptAction: (() -> Void)?
    private var transcriptEvents: [TranscriptEvent]
    private var snapshot: LiveTranscriptDebugSnapshot?
    private var emptyStateMessage: String
    private var emptyStateDetail: String?
    private var externalShowsEventStream: Binding<Bool>?
    private var speakerIdentityMap: Binding<SpeakerIdentityMap>?
    private var showsHeaderLogToggle: Bool
    @State private var internalShowsEventStream: Bool
    @State private var recentlyCopiedTranscript = false
    @State private var editingSpeaker: SpeakerID?
    @State private var showSpeakerDirectory = false
    @State private var autoScrollTracker = TranscriptAutoScrollTracker()
    private let liveEventLineLimit = 50
    private let eventStreamDrawerHeight: CGFloat = 190

    public init(
        events: [TranscriptEvent],
        transcriptEvents: [TranscriptEvent]? = nil,
        emptyStateMessage: String = "Waiting for speech...",
        emptyStateDetail: String? = nil,
        showsEventStreamByDefault: Bool = true
    ) {
        self.events = events
        self.eventDescriptions = nil
        self.totalEventDescriptionCount = nil
        self.copyAllEventDescriptions = nil
        self.copyTranscriptAction = nil
        self.clearTranscriptAction = nil
        self.transcriptEvents = transcriptEvents ?? events
        self.snapshot = nil
        self.emptyStateMessage = emptyStateMessage
        self.emptyStateDetail = emptyStateDetail
        self.externalShowsEventStream = nil
        self.speakerIdentityMap = nil
        self.showsHeaderLogToggle = true
        self._internalShowsEventStream = State(initialValue: showsEventStreamByDefault)
    }

    public init(
        eventDescriptions: [String],
        snapshot: LiveTranscriptDebugSnapshot,
        totalEventDescriptionCount: Int? = nil,
        emptyStateMessage: String = "Waiting for speech...",
        emptyStateDetail: String? = nil,
        showsEventStream: Binding<Bool>? = nil,
        showsEventStreamByDefault: Bool = true,
        showsHeaderLogToggle: Bool = true,
        speakerIdentityMap: Binding<SpeakerIdentityMap>? = nil,
        copyAllEventDescriptions: (() -> Void)? = nil,
        copyTranscript: (() -> Void)? = nil,
        clearTranscript: (() -> Void)? = nil
    ) {
        self.events = []
        self.eventDescriptions = eventDescriptions
        self.totalEventDescriptionCount = totalEventDescriptionCount
        self.copyAllEventDescriptions = copyAllEventDescriptions
        self.copyTranscriptAction = copyTranscript
        self.clearTranscriptAction = clearTranscript
        self.transcriptEvents = []
        self.snapshot = snapshot
        self.emptyStateMessage = emptyStateMessage
        self.emptyStateDetail = emptyStateDetail
        self.externalShowsEventStream = showsEventStream
        self.speakerIdentityMap = speakerIdentityMap
        self.showsHeaderLogToggle = showsHeaderLogToggle
        self._internalShowsEventStream = State(initialValue: showsEventStreamByDefault)
    }

    private var isShowingEventStream: Bool {
        externalShowsEventStream?.wrappedValue ?? internalShowsEventStream
    }

    private func toggleEventStream() {
        if let externalShowsEventStream {
            externalShowsEventStream.wrappedValue.toggle()
        } else {
            internalShowsEventStream.toggle()
        }
    }

    public var body: some View {
        let resolvedSnapshot = snapshot ?? LiveTranscriptDebugSnapshot(events: transcriptEvents)

        VStack(spacing: 0) {
            transcriptPanel(resolvedSnapshot)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if isShowingEventStream {
                Divider()
                eventStream
                    .frame(height: eventStreamDrawerHeight)
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func transcriptPanel(_ snapshot: LiveTranscriptDebugSnapshot) -> some View {
        let effectiveIdentityMap = speakerIdentityMap?.wrappedValue ?? SpeakerIdentityMap()
        let rawSpeakers = LiveTranscriptTurn.detectedSpeakerIDs(in: snapshot.stableTurns)
        let canonicalSpeakers = effectiveIdentityMap.canonicalSpeakerIDs(from: rawSpeakers)
        let displayedTurns = LiveTranscriptTurn.applying(effectiveIdentityMap, to: snapshot.stableTurns)
        let scrollToken = "\(displayedTurns.count)-\(displayedTurns.last?.text.count ?? 0)-\(snapshot.volatileText.count)"

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Label("Transcript", systemImage: "text.quote")
                    .font(.headline)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if snapshot.segmentCount > 0 || snapshot.processedDuration != nil {
                    Text(compactMetricsText(snapshot))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 8)

                if let identityBinding = speakerIdentityMap, !canonicalSpeakers.isEmpty {
                    Button {
                        showSpeakerDirectory.toggle()
                    } label: {
                        Label("Speakers (\(canonicalSpeakers.count))", systemImage: "person.2")
                    }
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .popover(isPresented: $showSpeakerDirectory, arrowEdge: .bottom) {
                        SpeakerDirectoryPopoverView(
                            availableSpeakers: rawSpeakers,
                            identityMap: identityBinding
                        )
                    }
                }

                if snapshot.hasTranscriptText {
                    if let clearTranscriptAction {
                        Button {
                            editingSpeaker = nil
                            clearTranscriptAction()
                        } label: {
                            Label("Clear", systemImage: "trash")
                        }
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                    }

                    Button {
                        if let copyTranscriptAction {
                            copyTranscriptAction()
                        } else {
                            copyTranscript(snapshot, identityMap: effectiveIdentityMap)
                        }
                        recentlyCopiedTranscript = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_400_000_000)
                            recentlyCopiedTranscript = false
                        }
                    } label: {
                        Label(
                            recentlyCopiedTranscript ? "Copied" : "Copy",
                            systemImage: recentlyCopiedTranscript ? "checkmark" : "doc.on.doc"
                        )
                    }
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                }

                if showsHeaderLogToggle {
                    Button {
                        toggleEventStream()
                    } label: {
                        Label(
                            eventLogToggleTitle,
                            systemImage: isShowingEventStream ? "terminal.fill" : "terminal"
                        )
                    }
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)

            Divider()

            if let identityBinding = speakerIdentityMap,
               let activeSpeaker = editingSpeaker {
                let canonicalActive = effectiveIdentityMap.canonicalID(for: activeSpeaker)
                if canonicalSpeakers.contains(canonicalActive) {
                    SpeakerRenameBarView(
                        speaker: canonicalActive,
                        availableSpeakers: canonicalSpeakers,
                        identityMap: identityBinding,
                        onDismiss: {
                            editingSpeaker = nil
                        }
                    )
                    Divider()
                }
            }

            ScrollViewReader { proxy in
                ZStack(alignment: .bottomTrailing) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            SpeakerTranscriptTurnsView(
                                turns: displayedTurns,
                                volatileText: snapshot.volatileLiveBubbleText(applying: effectiveIdentityMap),
                                volatileHasAttributedSpeaker: snapshot.volatileHasAttributedSpeaker,
                                emptyStateMessage: emptyStateMessage,
                                emptyStateDetail: emptyStateDetail,
                                highlightedSpeaker: editingSpeaker.map { effectiveIdentityMap.canonicalID(for: $0) },
                                onSelectSpeaker: speakerIdentityMap == nil ? nil : { speaker in
                                    let canonical = effectiveIdentityMap.canonicalID(for: speaker)
                                    if editingSpeaker.map({ effectiveIdentityMap.canonicalID(for: $0) }) == canonical {
                                        editingSpeaker = nil
                                    } else {
                                        editingSpeaker = canonical
                                    }
                                }
                            )
                            .padding(.horizontal, 24)
                            .padding(.top, 18)
                            .padding(.bottom, 12)

                            Color.clear
                                .frame(height: 16)
                                .id("transcript-bottom-anchor")
                        }
                        .modifier(TranscriptContentHeightObserver(
                            enabled: snapshot.hasTranscriptText && autoScrollTracker.isPinnedToBottom
                        ) {
                            guard autoScrollTracker.isPinnedToBottom else { return }
                            proxy.scrollTo("transcript-bottom-anchor", anchor: .bottom)
                        })
                    }
                    .modifier(TranscriptScrollPositionObserver { oldGeometry, newGeometry in
                        let shouldResnap = autoScrollTracker.handleGeometryChange(
                            from: oldGeometry,
                            to: newGeometry
                        )
                        if shouldResnap && snapshot.hasTranscriptText {
                            proxy.scrollTo("transcript-bottom-anchor", anchor: .bottom)
                            DispatchQueue.main.async {
                                guard autoScrollTracker.isPinnedToBottom else { return }
                                proxy.scrollTo("transcript-bottom-anchor", anchor: .bottom)
                            }
                        }
                    })
                    .onChange(of: scrollToken) {
                        guard autoScrollTracker.isPinnedToBottom else { return }
                        proxy.scrollTo("transcript-bottom-anchor", anchor: .bottom)
                        DispatchQueue.main.async {
                            guard autoScrollTracker.isPinnedToBottom else { return }
                            proxy.scrollTo("transcript-bottom-anchor", anchor: .bottom)
                        }
                    }
                    .onChange(of: snapshot.hasTranscriptText) { _, hasText in
                        if !hasText {
                            autoScrollTracker.resetForNewSession()
                        }
                    }

                    if !autoScrollTracker.isPinnedToBottom && snapshot.hasTranscriptText {
                        Button {
                            autoScrollTracker.snapToBottom()
                            withAnimation(.easeOut(duration: 0.18)) {
                                proxy.scrollTo("transcript-bottom-anchor", anchor: .bottom)
                            }
                        } label: {
                            Label("Jump to bottom", systemImage: "arrow.down")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .shadow(color: Color.black.opacity(0.22), radius: 6, y: 2)
                        .padding(.trailing, 18)
                        .padding(.bottom, 14)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
            }
            .frame(minHeight: 0, maxHeight: .infinity)
            .onChange(of: canonicalSpeakers) { _, speakers in
                if let activeSpeaker = editingSpeaker {
                    let canonical = effectiveIdentityMap.canonicalID(for: activeSpeaker)
                    if !speakers.contains(canonical) {
                        editingSpeaker = nil
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(CLSPlatformColor.textBackground)
    }

    private var eventLogToggleTitle: String {
        let count = totalEventDescriptionCount ?? eventLogLines.count
        return count > 0 ? "Log (\(count))" : "Log"
    }

    private func compactMetricsText(_ snapshot: LiveTranscriptDebugSnapshot) -> String {
        var parts: [String] = []
        if snapshot.segmentCount > 0 {
            parts.append("\(snapshot.segmentCount) segs")
        } else if snapshot.processedDuration != nil {
            parts.append("No speech")
        }
        if let processedDuration = snapshot.processedDuration {
            parts.append(LiveTranscriptTurn.formatTimestamp(processedDuration))
        }
        if let realTimeFactor = snapshot.realTimeFactor {
            parts.append("\(Self.format(realTimeFactor))×")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var eventStream: some View {
        let lines = eventLogLines
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Label("Live Log", systemImage: "list.bullet.rectangle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                if !lines.isEmpty {
                    let liveLinesCount = min(lines.count, liveEventLineLimit)
                    let totalLineCount = totalEventDescriptionCount ?? lines.count
                    Text("\(liveLinesCount)/\(totalLineCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if !lines.isEmpty {
                    Button {
                        if let copyAllEventDescriptions {
                            copyAllEventDescriptions()
                        } else {
                            copyEventLogLines(lines)
                        }
                    } label: {
                        Label("Copy All", systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                }
                Button {
                    toggleEventStream()
                } label: {
                    Image(systemName: "chevron.down")
                }
                .buttonStyle(.borderless)
                .help("Hide Live Log")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)

            Divider()

            if lines.isEmpty {
                Text("Provider activity will appear here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                LiveEventLogTailView(lines: Array(lines.suffix(liveEventLineLimit)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(CLSPlatformColor.windowBackground)
    }

    private var eventLogLines: [String] {
        if let eventDescriptions {
            return eventDescriptions
        }
        return events.map(Self.describe)
    }

    private func copyEventLogLines(_ lines: [String]) {
        copyToPasteboard(lines.joined(separator: "\n"))
    }

    private func copyTranscript(
        _ snapshot: LiveTranscriptDebugSnapshot,
        identityMap: SpeakerIdentityMap = SpeakerIdentityMap()
    ) {
        copyToPasteboard(snapshot.formattedTranscriptText(applying: identityMap))
    }

    private func copyToPasteboard(_ text: String) {
#if os(macOS)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
#elseif canImport(UIKit)
        UIPasteboard.general.string = text
#else
        _ = text
#endif
    }

    public static func describe(_ event: TranscriptEvent) -> String {
        switch event {
        case .started(let backend):
            return "started \(backend.displayName)"
        case .audioLevel(let level):
            return "level rms=\(format(level.rms)) peak=\(format(level.peak))"
        case .voiceActivity(let event):
            return "vad \(event.state.rawValue) \(format(event.startTime))-\(format(event.endTime))"
        case .diagnostic(let diagnostic):
            let time = diagnostic.time.map { " \(format($0))" } ?? ""
            return "debug \(diagnostic.source)\(time) \(diagnostic.message)"
        case .snapshot(let snapshot):
            let stableCount = snapshot.stable.segments.count
            if let volatileText = snapshot.volatile?.text, !volatileText.isEmpty {
                return "snapshot stable=\(stableCount) volatile \(volatileText)"
            }
            return "snapshot stable=\(stableCount)"
        case .progress(let progress):
            return "progress \(format(progress.processedDuration))"
        case .stats(let stats):
            return "stats rtf=\(stats.realTimeFactor.map(format) ?? "n/a") segments=\(stats.segmentCount)"
        case .completed(let transcript):
            return "completed \(transcript.segments.count) segments"
        }
    }

    private static func format(_ value: Float) -> String {
        String(format: "%.3f", value)
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.2f", value)
    }
}

struct TranscriptAutoScrollTracker: Equatable {
    struct GeometrySnapshot: Equatable {
        var offsetY: CGFloat
        var contentHeight: CGFloat
        var containerHeight: CGFloat

        var maxOffsetY: CGFloat {
            max(0, contentHeight - containerHeight)
        }

        var distanceFromBottom: CGFloat {
            max(0, maxOffsetY - offsetY)
        }
    }

    var isPinnedToBottom = true
    var bottomSnapThreshold: CGFloat = 36

    /// Updates pinned state from a scroll geometry change and returns `true` when the
    /// viewport shrank or content grew while pinned so the caller should re-anchor to bottom.
    @discardableResult
    mutating func handleGeometryChange(
        from oldValue: GeometrySnapshot,
        to newValue: GeometrySnapshot
    ) -> Bool {
        if newValue.maxOffsetY <= 1 {
            isPinnedToBottom = true
            return false
        }

        if newValue.distanceFromBottom <= bottomSnapThreshold {
            isPinnedToBottom = true
            return false
        }

        // User actively scrolled upward — immediately release follow-tail even if layout changed simultaneously.
        if newValue.offsetY < oldValue.offsetY - 1.5 {
            isPinnedToBottom = false
            return false
        }

        // Keep pinned when new transcript text grows content height OR when a header banner,
        // rename bar, log drawer, or window resize shrinks the viewport height while pinned.
        let contentGrew = newValue.contentHeight > oldValue.contentHeight + 0.5
        let viewportShrank = newValue.containerHeight < oldValue.containerHeight - 0.5
        if isPinnedToBottom && (contentGrew || viewportShrank) {
            return true
        }

        // Programmatic scroll (e.g. "Jump to bottom" animation or resnap) moving downward
        // toward the bottom should stay pinned until it lands within `bottomSnapThreshold`.
        let scrollingDown = newValue.offsetY > oldValue.offsetY + 0.5
        if isPinnedToBottom && scrollingDown {
            return false
        }

        if !contentGrew && !viewportShrank {
            isPinnedToBottom = false
        }
        return false
    }

    mutating func snapToBottom() {
        isPinnedToBottom = true
    }

    mutating func resetForNewSession() {
        isPinnedToBottom = true
    }
}

private struct TranscriptScrollPositionObserver: ViewModifier {
    var onGeometryChanged: (TranscriptAutoScrollTracker.GeometrySnapshot, TranscriptAutoScrollTracker.GeometrySnapshot) -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, iOS 18.0, *) {
            content.onScrollGeometryChange(for: TranscriptAutoScrollTracker.GeometrySnapshot.self) { geometry in
                TranscriptAutoScrollTracker.GeometrySnapshot(
                    offsetY: geometry.visibleRect.minY,
                    contentHeight: geometry.contentSize.height,
                    containerHeight: geometry.visibleRect.height
                )
            } action: { oldValue, newValue in
                onGeometryChanged(oldValue, newValue)
            }
        } else {
            content
        }
    }
}

private struct TranscriptContentHeightObserver: ViewModifier {
    var enabled: Bool
    var onHeightChanged: () -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, iOS 18.0, *) {
            content.onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { oldHeight, newHeight in
                guard enabled, abs(newHeight - oldHeight) > 0.5 else { return }
                onHeightChanged()
            }
        } else {
            content
        }
    }
}

private enum CLSPlatformColor {
    static var textBackground: Color {
#if os(macOS)
        Color(nsColor: .textBackgroundColor)
#elseif canImport(UIKit)
        Color(uiColor: .systemBackground)
#else
        Color(.background)
#endif
    }

    static var windowBackground: Color {
#if os(macOS)
        Color(nsColor: .windowBackgroundColor)
#elseif canImport(UIKit)
        Color(uiColor: .secondarySystemBackground)
#else
        Color(.background)
#endif
    }
}

private struct LiveEventLogTailView: View {
    var lines: [String]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(index)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .onAppear {
                scrollToBottom(proxy)
            }
            .onChange(of: lines) {
                scrollToBottom(proxy)
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        guard let lastIndex = lines.indices.last else { return }
        proxy.scrollTo(lastIndex, anchor: .bottom)
    }
}

public struct LiveTranscriptDebugSnapshot: Equatable {
    public private(set) var stableText = ""
    public private(set) var volatileText = ""
    public private(set) var stableDisplayText = ""
    public private(set) var volatileDisplayText = ""
    public private(set) var stableTurns: [LiveTranscriptTurn] = []
    public private(set) var volatileHasAttributedSpeaker = false
    public private(set) var processedDuration: TimeInterval?
    public private(set) var realTimeFactor: Double?
    public private(set) var segmentCount = 0

    private var stableSnapshotSignature = StableSnapshotSignature()
    private var latestStableText: String?
    private var latestStableDisplayText: String?
    private var latestStableTimeRange: String?
    private var stableDisplayLastIdentity: DisplaySpeakerIdentity?
    private var volatileTimeRange: String?
    private var volatileSegments: [TranscriptSegment] = []
    private var archivedTurns: [LiveTranscriptTurn] = []
    private var archivedStableText = ""
    private var archivedStableDisplayText = ""
    private var archivedSegmentCount = 0
    private var archivedProcessedDuration: TimeInterval = 0
    private var archivedLastIdentity: DisplaySpeakerIdentity?
    private var archivedLatestStableText: String?
    private var archivedLatestStableDisplayText: String?
    private var archivedLatestStableTimeRange: String?
    private var sessionEpoch = 0

    private static let stableDisplayCharacterLimit = 1_500
    private static let volatileDisplayCharacterLimit = 700
    private static let latestDisplayCharacterLimit = 300

    private struct StableSnapshotSignature: Equatable {
        var segmentCount = 0
        var lastSegmentID: UUID?
        var lastSegmentText = ""
        var lastSegmentStartTime: TimeInterval = 0
        var lastSegmentEndTime: TimeInterval = 0
        var speakerSignature: [SpeakerID?] = []
    }

    private enum DisplaySpeakerIdentity: Equatable {
        case speaker(SpeakerID)
        case unattributed
    }

    public init(events: [TranscriptEvent] = []) {
        for event in events {
            apply(event)
        }
    }

    public var transcriptText: String {
        guard !volatileText.isEmpty else {
            return stableText
        }

        guard !stableText.isEmpty else {
            return volatileText
        }

        return "\(stableText) \(volatileText)"
    }

    /// Formatted transcript text for clipboard export: includes speaker headers and
    /// paragraph breaks when speaker diarization turns are present.
    public var formattedTranscriptText: String {
        formattedTranscriptText(applying: SpeakerIdentityMap())
    }

    public func formattedTranscriptText(applying identityMap: SpeakerIdentityMap) -> String {
        let turns = LiveTranscriptTurn.applying(identityMap, to: stableTurns)
        let formatted = LiveTranscriptTurn.formattedTranscript(
            from: turns,
            volatileText: volatileLiveBubbleText(applying: identityMap)
        )
        return formatted.isEmpty ? transcriptText : formatted
    }

    public var hasTranscriptText: Bool {
        !stableText.isEmpty || !volatileText.isEmpty
    }

    public var latestText: String? {
        if !volatileText.isEmpty {
            return volatileText
        }

        return latestStableText
    }

    public var latestDisplayText: String? {
        if !volatileDisplayText.isEmpty {
            return volatileDisplayText
        }

        return latestStableDisplayText
    }

    /// Clean live volatile text for rendering in the streaming transcript bubble:
    /// omits the unattributed `[?]` prefix while a phrase is still volatile so text
    /// flows smoothly until speaker attribution or final commitment locks in.
    public var volatileLiveBubbleText: String {
        guard !volatileText.isEmpty else { return "" }
        if volatileHasAttributedSpeaker {
            return volatileDisplayText
        }
        return Self.displayText(volatileText, characterLimit: Self.volatileDisplayCharacterLimit)
    }

    public func volatileLiveBubbleText(applying identityMap: SpeakerIdentityMap) -> String {
        guard !volatileText.isEmpty else { return "" }
        guard volatileHasAttributedSpeaker else {
            return Self.displayText(volatileText, characterLimit: Self.volatileDisplayCharacterLimit)
        }
        guard !identityMap.isEmpty else {
            return volatileDisplayText
        }
        var chunks: [String] = []
        var previousCanonical: SpeakerID?
        for segment in volatileSegments {
            let trimmed = Self.trim(segment.text)
            guard !trimmed.isEmpty else { continue }
            if let speaker = segment.speaker {
                let canonical = identityMap.canonicalID(for: speaker)
                if previousCanonical != canonical {
                    chunks.append("[\(identityMap.displayName(for: canonical))] \(trimmed)")
                    previousCanonical = canonical
                } else {
                    chunks.append(trimmed)
                }
            } else {
                chunks.append(trimmed)
            }
        }
        return Self.displayText(chunks.joined(separator: " "), characterLimit: Self.volatileDisplayCharacterLimit)
    }

    public var liveFooterDisplayText: String? {
        if !volatileText.isEmpty {
            return volatileHasAttributedSpeaker
                ? volatileDisplayText
                : Self.displayText(volatileText, characterLimit: Self.latestDisplayCharacterLimit)
        }
        return latestStableDisplayText
    }

    public var latestTimeRange: String? {
        if !volatileText.isEmpty {
            return volatileTimeRange
        }

        return latestStableTimeRange
    }

    public var hasVolatileText: Bool {
        !volatileText.isEmpty
    }

    /// Archives the transcript captured so far so a restarted stream (for example after
    /// switching between Microphone and System Audio) preserves prior turns instead of
    /// clearing the transcript pane.
    public mutating func beginNewSessionPreservingTranscript() {
        if !volatileSegments.isEmpty {
            let offsetVolatileSegments = Self.offsetSegments(volatileSegments, by: archivedProcessedDuration)
            for segment in offsetVolatileSegments {
                let text = Self.trim(segment.text)
                guard !text.isEmpty else { continue }
                appendStableText(text, speaker: segment.speaker)
                appendStableTurn(segment: segment, text: text, timeOffset: 0)
                segmentCount += 1
                applyLatestStableSegment(segment, text: text)
            }
        }

        archivedTurns = stableTurns
        archivedStableText = stableText
        archivedStableDisplayText = stableDisplayText
        archivedSegmentCount = segmentCount
        archivedProcessedDuration = max(
            archivedProcessedDuration,
            processedDuration ?? 0,
            stableTurns.last?.endTime ?? 0
        )
        archivedLastIdentity = stableDisplayLastIdentity
        archivedLatestStableText = latestStableText
        archivedLatestStableDisplayText = latestStableDisplayText
        archivedLatestStableTimeRange = latestStableTimeRange
        sessionEpoch += 1
        stableSnapshotSignature = StableSnapshotSignature()
        applyVolatileTranscript(nil)
    }

    public mutating func apply(_ event: TranscriptEvent) {
        switch event {
        case .snapshot(let snapshot):
            apply(snapshot)
        case .progress(let progress):
            processedDuration = archivedProcessedDuration + progress.processedDuration
        case .stats(let stats):
            realTimeFactor = stats.realTimeFactor
        case .completed(let transcript):
            let nonEmptySegments = transcript.segments.filter { !Self.trim($0.text).isEmpty }
            let signature = Self.stableSnapshotSignature(for: transcript.segments)
            if !nonEmptySegments.isEmpty && signature != stableSnapshotSignature {
                applyStableSegments(
                    transcript.segments,
                    signature: signature
                )
            }
            applyVolatileTranscript(nil)
        case .started, .audioLevel, .voiceActivity, .diagnostic:
            break
        }
    }

    public mutating func apply(_ snapshot: StreamingTranscriptSnapshot) {
        let signature = Self.stableSnapshotSignature(for: snapshot.stable.segments)
        if signature != stableSnapshotSignature {
            applyStableSegments(snapshot.stable.segments, signature: signature)
        }
        applyVolatileTranscript(snapshot.volatile)
    }

    private mutating func applyStableSegments(_ segments: [TranscriptSegment], signature: StableSnapshotSignature) {
        guard !appendStableSegmentsIfPossible(segments, signature: signature) else { return }

        let nonEmptySegments = segments.compactMap { segment -> (segment: TranscriptSegment, text: String)? in
            let text = Self.trim(segment.text)
            guard !text.isEmpty else { return nil }
            return (segment, text)
        }

        let currentStableText = nonEmptySegments.map(\.text).joined(separator: " ")
        if archivedStableText.isEmpty {
            stableText = currentStableText
        } else if currentStableText.isEmpty {
            stableText = archivedStableText
        } else {
            stableText = archivedStableText + " " + currentStableText
        }

        if archivedStableDisplayText.isEmpty {
            stableDisplayText = Self.displayText(for: nonEmptySegments, characterLimit: Self.stableDisplayCharacterLimit)
        } else if nonEmptySegments.isEmpty {
            stableDisplayText = archivedStableDisplayText
        } else {
            let currentDisplayText = Self.displayText(
                for: nonEmptySegments,
                initialPreviousIdentity: archivedLastIdentity,
                characterLimit: Self.stableDisplayCharacterLimit
            )
            stableDisplayText = Self.displayText(
                archivedStableDisplayText + " " + currentDisplayText,
                characterLimit: Self.stableDisplayCharacterLimit
            )
        }

        stableTurns = archivedTurns + Self.turnsForSession(
            segments,
            epoch: sessionEpoch,
            timeOffset: archivedProcessedDuration
        )
        segmentCount = archivedSegmentCount + nonEmptySegments.count
        stableSnapshotSignature = signature
        stableDisplayLastIdentity = nonEmptySegments.last.map { Self.displayIdentity(for: $0.segment.speaker) } ?? archivedLastIdentity

        if let latest = nonEmptySegments.last {
            applyLatestStableSegment(latest.segment, text: latest.text, timeOffset: archivedProcessedDuration)
        } else {
            latestStableText = archivedLatestStableText
            latestStableDisplayText = archivedLatestStableDisplayText
            latestStableTimeRange = archivedLatestStableTimeRange
        }
    }

    private mutating func appendStableSegmentsIfPossible(
        _ segments: [TranscriptSegment],
        signature: StableSnapshotSignature
    ) -> Bool {
        let previousSourceSegmentCount = stableSnapshotSignature.segmentCount
        guard signature.segmentCount >= previousSourceSegmentCount else { return false }

        if previousSourceSegmentCount > 0 {
            let previousLastIndex = previousSourceSegmentCount - 1
            guard segments.indices.contains(previousLastIndex),
                  Self.segment(segments[previousLastIndex], matches: stableSnapshotSignature) else {
                return false
            }
            let currentSpeakerPrefix = Array(signature.speakerSignature.prefix(previousSourceSegmentCount))
            guard currentSpeakerPrefix == stableSnapshotSignature.speakerSignature else {
                return false
            }
        }

        var appendedNonEmptyCount = 0
        var shouldRebuildTurns = false
        var sawUnattributedTail = stableSnapshotSignature.speakerSignature.last == .some(nil)
            || stableTurns.dropFirst(archivedTurns.count).contains { $0.speaker == nil }
        for segment in segments.dropFirst(previousSourceSegmentCount) {
            let text = Self.trim(segment.text)
            guard !text.isEmpty else { continue }

            appendStableText(text, speaker: segment.speaker)
            if segment.speaker != nil, sawUnattributedTail {
                // Newly attributed segment may absorb a leading unattributed prefix or
                // separate a provisionally-attached trailing unattributed segment.
                shouldRebuildTurns = true
            } else {
                appendStableTurn(segment: segment, text: text, timeOffset: archivedProcessedDuration)
                if segment.speaker == nil {
                    sawUnattributedTail = true
                }
            }
            appendedNonEmptyCount += 1
            applyLatestStableSegment(segment, text: text, timeOffset: archivedProcessedDuration)
        }

        if shouldRebuildTurns {
            stableTurns = archivedTurns + Self.turnsForSession(
                segments,
                epoch: sessionEpoch,
                timeOffset: archivedProcessedDuration
            )
        }

        segmentCount += appendedNonEmptyCount
        stableSnapshotSignature = signature
        return true
    }

    private mutating func appendStableTurn(
        segment: TranscriptSegment,
        text: String,
        timeOffset: TimeInterval
    ) {
        let startTime = segment.startTime + timeOffset
        let endTime = max(segment.startTime, segment.endTime) + timeOffset
        let currentSessionTurnCount = stableTurns.count - archivedTurns.count
        if currentSessionTurnCount > 0, var last = stableTurns.last,
           last.speaker == segment.speaker
            || LiveTranscriptTurn.isAttachingPunctuation(text)
            || (segment.speaker == nil && last.speaker != nil) {
            last.text = LiveTranscriptTurn.appendTurnText(text, to: last.text)
            last.endTime = max(last.endTime, endTime)
            stableTurns[stableTurns.count - 1] = last
        } else {
            stableTurns.append(LiveTranscriptTurn(
                id: Self.turnID(epoch: sessionEpoch, index: currentSessionTurnCount),
                speaker: segment.speaker,
                speakerLabel: segment.speaker.map(LiveTranscriptTurn.displayName(for:)),
                text: text,
                startTime: startTime,
                endTime: endTime
            ))
        }
    }

    private mutating func appendStableText(_ text: String, speaker: SpeakerID?) {
        if stableText.isEmpty {
            stableText = text
        } else {
            stableText += " " + text
        }

        let identity = Self.displayIdentity(for: speaker)
        let displayAppend = Self.labeledText(text, identity: identity, previousIdentity: stableDisplayLastIdentity)
        stableDisplayText = Self.displayText(
            stableDisplayText.isEmpty ? displayAppend : stableDisplayText + " " + displayAppend,
            characterLimit: Self.stableDisplayCharacterLimit
        )
        stableDisplayLastIdentity = identity
    }

    private mutating func applyLatestStableSegment(
        _ segment: TranscriptSegment,
        text: String,
        timeOffset: TimeInterval = 0
    ) {
        latestStableText = text
        latestStableDisplayText = Self.displayText(
            Self.labeledText(text, identity: Self.displayIdentity(for: segment.speaker), previousIdentity: nil),
            characterLimit: Self.latestDisplayCharacterLimit
        )
        latestStableTimeRange = Self.formatTimeRange(
            start: segment.startTime + timeOffset,
            end: segment.endTime + timeOffset
        )
    }

    private mutating func applyVolatileTranscript(_ transcript: Transcript?) {
        guard let transcript else {
            volatileText = ""
            volatileDisplayText = ""
            volatileHasAttributedSpeaker = false
            volatileTimeRange = nil
            volatileSegments = []
            return
        }

        let segments = transcript.segments.filter { !Self.trim($0.text).isEmpty }
        guard let first = segments.first,
              let last = segments.last else {
            volatileText = ""
            volatileDisplayText = ""
            volatileHasAttributedSpeaker = false
            volatileTimeRange = nil
            volatileSegments = []
            return
        }

        let displaySegments = segments.map { (segment: $0, text: Self.trim($0.text)) }
        volatileText = displaySegments.map(\.text).joined(separator: " ")
        volatileHasAttributedSpeaker = segments.contains { $0.speaker != nil }
        volatileDisplayText = Self.displayText(for: displaySegments, characterLimit: Self.volatileDisplayCharacterLimit)
        volatileTimeRange = Self.formatTimeRange(
            start: first.startTime + archivedProcessedDuration,
            end: last.endTime + archivedProcessedDuration
        )
        volatileSegments = segments
    }

    private static func turnID(epoch: Int, index: Int) -> String {
        epoch == 0 ? "turn-\(index)" : "epoch-\(epoch)-turn-\(index)"
    }

    private static func offsetSegments(_ segments: [TranscriptSegment], by offset: TimeInterval) -> [TranscriptSegment] {
        guard offset > 0 else { return segments }
        return segments.map { segment in
            let offsetWords: [TranscriptWord] = segment.words.map { word in
                TranscriptWord(
                    id: word.id,
                    text: word.text,
                    startTime: word.startTime + offset,
                    endTime: word.endTime + offset,
                    confidence: word.confidence,
                    speaker: word.speaker
                )
            }
            return TranscriptSegment(
                id: segment.id,
                text: segment.text,
                startTime: segment.startTime + offset,
                endTime: segment.endTime + offset,
                words: offsetWords,
                speaker: segment.speaker,
                confidence: segment.confidence
            )
        }
    }

    private static func turnsForSession(
        _ segments: [TranscriptSegment],
        epoch: Int,
        timeOffset: TimeInterval
    ) -> [LiveTranscriptTurn] {
        let baseTurns = LiveTranscriptTurn.turns(from: offsetSegments(segments, by: timeOffset))
        guard epoch > 0 else { return baseTurns }
        return baseTurns.enumerated().map { index, turn in
            var copy = turn
            copy.id = turnID(epoch: epoch, index: index)
            return copy
        }
    }

    private static func trim(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func displayText(_ text: String, characterLimit: Int) -> String {
        guard text.count > characterLimit else {
            return text
        }

        let suffix = text.suffix(characterLimit)
        let slicedMidWord: Bool
        if suffix.startIndex > text.startIndex {
            let previousIndex = text.index(before: suffix.startIndex)
            slicedMidWord = !text[previousIndex].isWhitespace
        } else {
            slicedMidWord = false
        }

        let wordAligned: Substring
        if slicedMidWord, let firstWhitespace = suffix.firstIndex(where: \.isWhitespace) {
            wordAligned = suffix[firstWhitespace...]
        } else {
            wordAligned = suffix
        }

        let trimmed = wordAligned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "... " + suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "... " + trimmed
    }

    private static func displayText(
        for segments: [(segment: TranscriptSegment, text: String)],
        initialPreviousIdentity: DisplaySpeakerIdentity? = nil,
        characterLimit: Int
    ) -> String {
        var previousIdentity = initialPreviousIdentity
        let text = segments.map { item in
            let identity = displayIdentity(for: item.segment.speaker)
            let labeled = labeledText(item.text, identity: identity, previousIdentity: previousIdentity)
            previousIdentity = identity
            return labeled
        }
        .joined(separator: " ")
        return displayText(text, characterLimit: characterLimit)
    }

    private static func labeledText(
        _ text: String,
        identity: DisplaySpeakerIdentity,
        previousIdentity: DisplaySpeakerIdentity?
    ) -> String {
        guard identity != previousIdentity else {
            return text
        }
        return "[\(displayName(for: identity))] \(text)"
    }

    private static func displayIdentity(for speaker: SpeakerID?) -> DisplaySpeakerIdentity {
        speaker.map(DisplaySpeakerIdentity.speaker) ?? .unattributed
    }

    private static func displayName(for identity: DisplaySpeakerIdentity) -> String {
        switch identity {
        case .speaker(let speaker):
            return LiveTranscriptTurn.displayName(for: speaker)
        case .unattributed:
            return "?"
        }
    }

    private static func stableSnapshotSignature(for segments: [TranscriptSegment]) -> StableSnapshotSignature {
        guard let last = segments.last else {
            return StableSnapshotSignature()
        }

        return StableSnapshotSignature(
            segmentCount: segments.count,
            lastSegmentID: last.id,
            lastSegmentText: trim(last.text),
            lastSegmentStartTime: last.startTime,
            lastSegmentEndTime: last.endTime,
            speakerSignature: segments.map(\.speaker)
        )
    }

    private static func segment(_ segment: TranscriptSegment, matches signature: StableSnapshotSignature) -> Bool {
        signature.lastSegmentID == segment.id &&
            signature.lastSegmentText == trim(segment.text) &&
            signature.lastSegmentStartTime == segment.startTime &&
            signature.lastSegmentEndTime == segment.endTime &&
            signature.speakerSignature.last == segment.speaker
    }

    private static func formatTimeRange(start: TimeInterval, end: TimeInterval) -> String {
        "\(format(start))-\(format(end))"
    }

    private static func format(_ value: TimeInterval) -> String {
        String(format: "%.2f", value)
    }
}
