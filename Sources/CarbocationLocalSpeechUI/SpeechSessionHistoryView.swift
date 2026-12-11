import AVFoundation
import CarbocationLocalSpeech
import Observation
import SwiftUI

#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

@MainActor
@Observable
final class SpeechSessionAudioPlayer {
    private(set) var loadedURL: URL?
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var errorMessage: String?

    @ObservationIgnored
    private var player: AVAudioPlayer?
    @ObservationIgnored
    private var progressTask: Task<Void, Never>?

    func load(url: URL?) {
        guard loadedURL != url else { return }
        stop()
        loadedURL = url
        errorMessage = nil
        currentTime = 0
        duration = 0
        player = nil

        guard let url else { return }
        guard FileManager.default.fileExists(atPath: url.path) else {
            errorMessage = "Audio file is missing."
            return
        }

        do {
            let audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer.prepareToPlay()
            player = audioPlayer
            duration = max(0, audioPlayer.duration)
        } catch {
            errorMessage = "Could not load audio: \(error.localizedDescription)"
        }
    }

    func togglePlayback() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        guard let player else { return }
        if player.currentTime >= player.duration - 0.05, player.duration > 0 {
            player.currentTime = 0
            currentTime = 0
        }
#if os(iOS)
        let audioSession = AVAudioSession.sharedInstance()
        try? audioSession.setCategory(.playback, mode: .spokenAudio)
        try? audioSession.setActive(true)
#endif
        if player.play() {
            isPlaying = true
            startProgressLoop()
        } else {
            errorMessage = "Could not start audio playback."
        }
    }

    func pause() {
        player?.pause()
        isPlaying = false
        stopProgressLoop()
        if let player {
            currentTime = player.currentTime
        }
    }

    func stop() {
        stopProgressLoop()
        player?.stop()
        player?.currentTime = 0
        isPlaying = false
        currentTime = 0
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        let clamped = min(max(0, time), max(0, player.duration))
        player.currentTime = clamped
        currentTime = clamped
    }

    private func startProgressLoop() {
        stopProgressLoop()
        progressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let player = self.player else { return }
                self.currentTime = player.currentTime
                if !player.isPlaying {
                    self.isPlaying = false
                    if self.duration > 0, self.currentTime >= self.duration - 0.08 {
                        self.currentTime = 0
                        player.currentTime = 0
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    private func stopProgressLoop() {
        progressTask?.cancel()
        progressTask = nil
    }
}

@MainActor
public struct SpeechSessionHistoryView: View {
    private let store: SpeechSessionStore
    private let activeSessionID: UUID?
    private let refreshToken: Int
    private let onExportSession: (@MainActor (SpeechSession) -> Void)?
    private let onSessionsChanged: (@MainActor ([SpeechSessionMetadata]) -> Void)?

    @State private var sessions: [SpeechSessionMetadata] = []
    @State private var searchQuery = ""
    @State private var selectedSessionID: UUID?
    @State private var loadedSession: SpeechSession?
    @State private var draftTitle = ""
    @State private var editingSpeaker: SpeakerID?
    @State private var showSpeakerDirectory = false
    @State private var recentlyCopied = false
    @State private var sessionPendingDelete: SpeechSessionMetadata?
    @State private var sessionPendingAudioDelete: SpeechSessionMetadata?
    @State private var errorMessage: String?
    @State private var isScrubbingAudio = false
    @State private var scrubbedTime: TimeInterval = 0
    @State private var audioPlayer = SpeechSessionAudioPlayer()
    @State private var searchTask: Task<Void, Never>?
    @FocusState private var isTitleFieldFocused: Bool

    public init(
        store: SpeechSessionStore,
        activeSessionID: UUID? = nil,
        refreshToken: Int = 0,
        onExportSession: (@MainActor (SpeechSession) -> Void)? = nil,
        onSessionsChanged: (@MainActor ([SpeechSessionMetadata]) -> Void)? = nil
    ) {
        self.store = store
        self.activeSessionID = activeSessionID
        self.refreshToken = refreshToken
        self.onExportSession = onExportSession
        self.onSessionsChanged = onSessionsChanged
    }

    private var totalStorageBytes: Int64 {
        sessions.reduce(0) { $0 + $1.bundleByteSize }
    }

    public var body: some View {
        Group {
#if os(macOS)
            HStack(spacing: 0) {
                sessionListColumn
                    .frame(width: 290)
                Divider()
                sessionDetailPane
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            }
#else
            if loadedSession != nil {
                sessionDetailPane
            } else {
                sessionListColumn
            }
#endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            await reloadSessions(preserveSelection: true)
        }
        .onChange(of: refreshToken) { _, _ in
            Task {
                await reloadSessions(preserveSelection: true)
            }
        }
        .onChange(of: searchQuery) { _, _ in
            searchTask?.cancel()
            searchTask = Task {
                try? await Task.sleep(nanoseconds: 140_000_000)
                guard !Task.isCancelled else { return }
                await reloadSessions(preserveSelection: true)
            }
        }
        .onChange(of: selectedSessionID) { _, newID in
            editingSpeaker = nil
            showSpeakerDirectory = false
            Task {
                await loadSelectedSession(id: newID)
            }
        }
        .onDisappear {
            searchTask?.cancel()
            audioPlayer.stop()
        }
        .alert(
            "Delete saved session?",
            isPresented: Binding(
                get: { sessionPendingDelete != nil },
                set: { if !$0 { sessionPendingDelete = nil } }
            ),
            presenting: sessionPendingDelete
        ) { metadata in
            Button("Delete", role: .destructive) {
                Task { await deleteSession(metadata) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { metadata in
            Text("This removes \"\(metadata.title)\" and its saved files (\(Self.formatBytes(metadata.bundleByteSize))) from disk.")
        }
        .alert(
            "Delete recorded audio?",
            isPresented: Binding(
                get: { sessionPendingAudioDelete != nil },
                set: { if !$0 { sessionPendingAudioDelete = nil } }
            ),
            presenting: sessionPendingAudioDelete
        ) { metadata in
            Button("Delete Audio", role: .destructive) {
                Task { await deleteAudio(for: metadata) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { metadata in
            let sizeText = metadata.audioByteSize.map(Self.formatBytes) ?? "recorded audio"
            Text("This removes the audio file (\(sizeText)) to free disk space while keeping the transcript and speaker labels.")
        }
    }

    private var sessionListColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Search history...", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(platformControlBackground, in: RoundedRectangle(cornerRadius: 8))
            .padding(12)

            Divider()

            if sessions.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: searchQuery.isEmpty ? "clock.arrow.circlepath" : "magnifyingglass")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text(searchQuery.isEmpty ? "No saved sessions yet" : "No matching sessions")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(
                        searchQuery.isEmpty
                            ? "Live and file transcriptions auto-save here with speaker renames and optional audio."
                            : "Try searching by title, speaker name, or spoken words."
                    )
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(sessions) { metadata in
                            sessionRow(metadata)
                        }
                    }
                    .padding(10)
                }
                .frame(minHeight: 0, maxHeight: .infinity)
            }

            Divider()

            HStack(spacing: 8) {
                Text("\(sessions.count) \(sessions.count == 1 ? "session" : "sessions") · \(Self.formatBytes(totalStorageBytes))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

#if os(macOS)
                Button {
                    openSessionsFolder()
                } label: {
                    Image(systemName: "folder")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Show Sessions folder in Finder")
#endif
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(platformWindowBackground)
        }
        .frame(maxHeight: .infinity)
        .background(platformWindowBackground)
    }

    private func sessionRow(_ metadata: SpeechSessionMetadata) -> some View {
        let isSelected = selectedSessionID == metadata.id
        let isLiveActive = activeSessionID == metadata.id

        return Button {
            selectedSessionID = metadata.id
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: metadata.sourceKind.systemImageName)
                        .font(.caption2)
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)

                    Text(metadata.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    if isLiveActive || metadata.status == .recording {
                        Text("Live")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.18), in: Capsule())
                            .foregroundStyle(.green)
                    } else if metadata.status == .interrupted {
                        Text("Recovered")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }

                HStack(spacing: 6) {
                    Text(metadata.createdAt.formatted(date: .abbreviated, time: .shortened))
                    if metadata.duration > 0 {
                        Text("·")
                        Text(Self.formatDuration(metadata.duration))
                    }
                    if metadata.speakerCount > 0 {
                        Text("·")
                        Text("\(metadata.speakerCount) spk")
                    }
                    if metadata.audioFilename != nil {
                        Image(systemName: "waveform.circle.fill")
                            .foregroundStyle(Color.accentColor.opacity(0.85))
                    }
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)

                if !metadata.transcriptExcerpt.isEmpty {
                    Text(metadata.transcriptExcerpt)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? Color.accentColor.opacity(0.15) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.35) : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
#if os(macOS)
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([store.sessionDirectory(for: metadata.id)])
            }
#endif
            if metadata.audioFilename != nil {
                Button("Delete Recorded Audio", role: .destructive) {
                    sessionPendingAudioDelete = metadata
                }
            }
            Button("Delete Session", role: .destructive) {
                sessionPendingDelete = metadata
            }
        }
    }

    @ViewBuilder
    private var sessionDetailPane: some View {
        if let session = loadedSession {
            sessionDetailContent(session)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "text.quote")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(sessions.isEmpty ? "Start a live or file transcription to build your history." : "Select a session to view its transcript.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(platformTextBackground)
        }
    }

    private func sessionDetailContent(_ session: SpeechSession) -> some View {
        let rawTranscript = session.rawDisplayTranscript
        let identityBinding = speakerIdentityBinding(for: session)
        let identityMap = session.payload.speakerIdentityMap
        let rawTurns = LiveTranscriptTurn.turns(from: rawTranscript.segments)
        let rawSpeakers = LiveTranscriptTurn.detectedSpeakerIDs(in: rawTurns)
        let canonicalSpeakers = identityMap.canonicalSpeakerIDs(from: rawSpeakers)
        let turns = LiveTranscriptTurn.applying(identityMap, to: rawTurns)

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
#if !os(macOS)
                    Button {
                        audioPlayer.stop()
                        selectedSessionID = nil
                        loadedSession = nil
                    } label: {
                        Label("History", systemImage: "chevron.left")
                    }
                    .controlSize(.small)
#endif
                    TextField("Session title", text: $draftTitle)
                        .textFieldStyle(.plain)
                        .font(.title3.weight(.semibold))
                        .focused($isTitleFieldFocused)
                        .onSubmit {
                            commitTitleEdit(for: session)
                        }
                        .onChange(of: isTitleFieldFocused) { _, focused in
                            if !focused {
                                commitTitleEdit(for: session)
                            }
                        }

                    Spacer(minLength: 8)

                    if !canonicalSpeakers.isEmpty {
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

                    if !rawTranscript.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            let formatted = LiveTranscriptTurn.formattedTranscript(from: turns)
                            copyToPasteboard(formatted.isEmpty ? session.displayTranscript.text : formatted)
                            recentlyCopied = true
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 1_400_000_000)
                                recentlyCopied = false
                            }
                        } label: {
                            Label(
                                recentlyCopied ? "Copied" : "Copy",
                                systemImage: recentlyCopied ? "checkmark" : "doc.on.doc"
                            )
                        }
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                    }

                    if let onExportSession {
                        Button {
                            onExportSession(session)
                        } label: {
                            Label("Export ZIP", systemImage: "square.and.arrow.up")
                        }
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                    }

                    Button(role: .destructive) {
                        sessionPendingDelete = session.metadata
                    } label: {
                        Image(systemName: "trash")
                    }
                    .controlSize(.small)
                    .help("Delete session")
                }

                HStack(spacing: 8) {
                    Label(session.metadata.sourceKind.displayName, systemImage: session.metadata.sourceKind.systemImageName)
                    Text("·")
                    Text(session.metadata.createdAt.formatted(date: .abbreviated, time: .shortened))
                    if session.metadata.duration > 0 {
                        Text("·")
                        Text(Self.formatDuration(session.metadata.duration))
                    }
                    if let modelName = session.metadata.transcriptionModelName {
                        Text("·")
                        Text(modelName)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Text("·")
                    Text("\(session.metadata.wordCount) words")
                    Text("·")
                    Text(Self.formatBytes(session.metadata.bundleByteSize))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(platformWindowBackground)

            if let audioFilename = session.metadata.audioFilename {
                Divider()
                audioPlaybackBar(session: session, audioFilename: audioFilename)
            }

            Divider()

            if let activeSpeaker = editingSpeaker {
                let canonicalActive = identityMap.canonicalID(for: activeSpeaker)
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

            ScrollView {
                SpeakerTranscriptTurnsView(
                    turns: turns,
                    emptyStateMessage: "No transcript text saved for this session.",
                    highlightedSpeaker: editingSpeaker.map { identityMap.canonicalID(for: $0) },
                    onSelectSpeaker: { speaker in
                        let canonical = identityMap.canonicalID(for: speaker)
                        if editingSpeaker.map({ identityMap.canonicalID(for: $0) }) == canonical {
                            editingSpeaker = nil
                        } else {
                            editingSpeaker = canonical
                        }
                    }
                )
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
            }
            .frame(minHeight: 0, maxHeight: .infinity)
            .background(platformTextBackground)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func audioPlaybackBar(session: SpeechSession, audioFilename: String) -> some View {
        let displayedTime = isScrubbingAudio ? scrubbedTime : audioPlayer.currentTime
        let totalDuration = max(audioPlayer.duration, session.metadata.duration, 0.01)

        return HStack(spacing: 10) {
            Button {
                audioPlayer.togglePlayback()
            } label: {
                Image(systemName: audioPlayer.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 14)
            }
            .controlSize(.small)
            .disabled(audioPlayer.errorMessage != nil)

            Text(Self.formatDuration(displayedTime))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 34, alignment: .trailing)

            Slider(
                value: Binding(
                    get: { min(displayedTime, totalDuration) },
                    set: { newValue in
                        scrubbedTime = newValue
                    }
                ),
                in: 0...totalDuration,
                onEditingChanged: { editing in
                    isScrubbingAudio = editing
                    if !editing {
                        audioPlayer.seek(to: scrubbedTime)
                    }
                }
            )
            .controlSize(.small)
            .disabled(audioPlayer.errorMessage != nil)

            Text(Self.formatDuration(audioPlayer.duration > 0 ? audioPlayer.duration : session.metadata.duration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 34, alignment: .leading)

            if let audioBytes = session.metadata.audioByteSize {
                Text(Self.formatBytes(audioBytes))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: true, vertical: false)
            }

            if activeSessionID != session.id {
                Button(role: .destructive) {
                    sessionPendingAudioDelete = session.metadata
                } label: {
                    Label("Delete Audio", systemImage: "waveform.slash")
                        .font(.caption)
                }
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .help("Remove \(audioFilename) to free disk space while keeping the transcript")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(platformWindowBackground)
    }

    private func speakerIdentityBinding(for session: SpeechSession) -> Binding<SpeakerIdentityMap> {
        Binding(
            get: {
                loadedSession?.id == session.id
                    ? (loadedSession?.payload.speakerIdentityMap ?? session.payload.speakerIdentityMap)
                    : session.payload.speakerIdentityMap
            },
            set: { newValue in
                guard var current = loadedSession, current.id == session.id else { return }
                current.payload.speakerIdentityMap = newValue
                loadedSession = current
                Task {
                    await persistSpeakerIdentityMap(newValue, for: session.id)
                }
            }
        )
    }

    private func reloadSessions(preserveSelection: Bool) async {
        do {
            let fetched = try await store.listSessions(matching: searchQuery)
            sessions = fetched
            onSessionsChanged?(fetched)
            errorMessage = nil

            if preserveSelection,
               let currentID = selectedSessionID,
               fetched.contains(where: { $0.id == currentID }) {
                if loadedSession?.id != currentID || activeSessionID == currentID {
                    await loadSelectedSession(id: currentID)
                }
                return
            }

#if os(macOS)
            if let firstID = fetched.first?.id {
                if selectedSessionID != firstID {
                    selectedSessionID = firstID
                } else {
                    await loadSelectedSession(id: firstID)
                }
            } else {
                selectedSessionID = nil
                loadedSession = nil
                audioPlayer.load(url: nil)
            }
#else
            if let currentID = selectedSessionID, !fetched.contains(where: { $0.id == currentID }) {
                selectedSessionID = nil
                loadedSession = nil
                audioPlayer.load(url: nil)
            }
#endif
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadSelectedSession(id: UUID?) async {
        guard let id else {
            loadedSession = nil
            draftTitle = ""
            audioPlayer.load(url: nil)
            return
        }

        do {
            let session = try await store.loadSession(id: id)
            guard selectedSessionID == id else { return }
            loadedSession = session
            if !isTitleFieldFocused {
                draftTitle = session.metadata.title
            }
            if let audioFilename = session.metadata.audioFilename {
                let url = store.audioFileURL(for: id, filename: audioFilename)
                audioPlayer.load(url: url)
            } else {
                audioPlayer.load(url: nil)
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func commitTitleEdit(for session: SpeechSession) {
        let trimmed = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            draftTitle = session.metadata.title
            return
        }
        guard trimmed != session.metadata.title else { return }

        Task {
            do {
                let updated = try await store.updateMetadata(
                    id: session.id,
                    title: trimmed,
                    isTitleCustomized: true
                )
                if loadedSession?.id == session.id {
                    loadedSession?.metadata = updated
                }
                await reloadSessions(preserveSelection: true)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func persistSpeakerIdentityMap(_ map: SpeakerIdentityMap, for sessionID: UUID) async {
        do {
            let updated = try await store.updateSpeakerIdentityMap(id: sessionID, speakerIdentityMap: map)
            if loadedSession?.id == sessionID {
                loadedSession = updated
            }
            if let index = sessions.firstIndex(where: { $0.id == sessionID }) {
                sessions[index] = updated.metadata
                onSessionsChanged?(sessions)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteSession(_ metadata: SpeechSessionMetadata) async {
        do {
            if selectedSessionID == metadata.id {
                audioPlayer.stop()
                audioPlayer.load(url: nil)
                loadedSession = nil
                selectedSessionID = nil
            }
            try await store.deleteSession(id: metadata.id)
            sessionPendingDelete = nil
            await reloadSessions(preserveSelection: true)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteAudio(for metadata: SpeechSessionMetadata) async {
        do {
            if selectedSessionID == metadata.id {
                audioPlayer.stop()
                audioPlayer.load(url: nil)
            }
            let updated = try await store.deleteAudio(for: metadata.id)
            if loadedSession?.id == metadata.id {
                loadedSession?.metadata = updated
            }
            sessionPendingAudioDelete = nil
            await reloadSessions(preserveSelection: true)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

#if os(macOS)
    private func openSessionsFolder() {
        do {
            try FileManager.default.createDirectory(at: store.rootDirectory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(store.rootDirectory)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
#endif

    private func copyToPasteboard(_ text: String) {
#if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
#elseif canImport(UIKit)
        UIPasteboard.general.string = text
#endif
    }

    private var platformWindowBackground: Color {
#if os(macOS)
        Color(nsColor: .windowBackgroundColor)
#elseif canImport(UIKit)
        Color(uiColor: .systemBackground)
#else
        Color.clear
#endif
    }

    private var platformControlBackground: Color {
#if os(macOS)
        Color(nsColor: .controlBackgroundColor)
#elseif canImport(UIKit)
        Color(uiColor: .secondarySystemBackground)
#else
        Color.clear
#endif
    }

    private var platformTextBackground: Color {
#if os(macOS)
        Color(nsColor: .textBackgroundColor)
#elseif canImport(UIKit)
        Color(uiColor: .systemBackground)
#else
        Color.clear
#endif
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let totalSeconds = max(0, Int(seconds.rounded()))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let remainder = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainder)
        }
        return String(format: "%d:%02d", minutes, remainder)
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
