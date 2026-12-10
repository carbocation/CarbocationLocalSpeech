import CarbocationLocalSpeech
import SwiftUI

/// Non-scrolling inline rename & merge bar docked outside the transcript `ScrollView`
/// so live speech updates and auto-scrolling never steal keyboard focus while typing.
@MainActor
public struct SpeakerRenameBarView: View {
    public var speaker: SpeakerID
    public var availableSpeakers: [SpeakerID]
    @Binding public var identityMap: SpeakerIdentityMap
    public var onDismiss: () -> Void

    @State private var draftName: String
    @State private var initialCustomName: String?
    @State private var isSyncingDraft = false
    @FocusState private var isTextFieldFocused: Bool

    public init(
        speaker: SpeakerID,
        availableSpeakers: [SpeakerID],
        identityMap: Binding<SpeakerIdentityMap>,
        onDismiss: @escaping () -> Void
    ) {
        let canonical = identityMap.wrappedValue.canonicalID(for: speaker)
        self.speaker = canonical
        self.availableSpeakers = availableSpeakers
        self._identityMap = identityMap
        self.onDismiss = onDismiss
        let existing = identityMap.wrappedValue.customDisplayName(for: canonical)
        self._draftName = State(initialValue: existing ?? "")
        self._initialCustomName = State(initialValue: existing)
    }

    private var canonicalSpeaker: SpeakerID {
        identityMap.canonicalID(for: speaker)
    }

    private var defaultLabel: String {
        SpeakerIdentityMap.defaultDisplayName(for: canonicalSpeaker)
    }

    private var otherSpeakers: [SpeakerID] {
        availableSpeakers
            .map { identityMap.canonicalID(for: $0) }
            .reduce(into: [SpeakerID]()) { result, id in
                guard id != canonicalSpeaker, !result.contains(id) else { return }
                result.append(id)
            }
    }

    private var mergedSources: [SpeakerID] {
        identityMap.mergedSourceIDs(for: canonicalSpeaker)
    }

    private var accent: Color {
        LiveTranscriptTurn.speakerAccentColor(for: canonicalSpeaker)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(accent)
                        .frame(width: 8, height: 8)
                    Text(defaultLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(accent)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(accent.opacity(0.14), in: Capsule())
                .fixedSize(horizontal: true, vertical: false)

                TextField("Rename \(defaultLabel)...", text: $draftName)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout)
                    .focused($isTextFieldFocused)
                    .frame(minWidth: 140, maxWidth: 260)
                    .onChange(of: draftName) { _, newValue in
                        guard !isSyncingDraft else { return }
                        identityMap.setDisplayName(newValue, for: canonicalSpeaker)
                    }
                    .onSubmit {
                        identityMap.setDisplayName(draftName, for: canonicalSpeaker)
                        onDismiss()
                    }
#if os(macOS)
                    .onExitCommand {
                        cancelAndDismiss()
                    }
#endif

                Button("Done") {
                    identityMap.setDisplayName(draftName, for: canonicalSpeaker)
                    onDismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)

                if !otherSpeakers.isEmpty {
                    Menu {
                        ForEach(otherSpeakers, id: \.rawValue) { target in
                            Button {
                                identityMap.merge(canonicalSpeaker, into: target)
                                onDismiss()
                            } label: {
                                Text(identityMap.displayName(for: target))
                            }
                        }
                    } label: {
                        Label("Same as...", systemImage: "arrow.triangle.merge")
                    }
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Merge \(defaultLabel) into another speaker")
                }

                if identityMap.customDisplayName(for: canonicalSpeaker) != nil {
                    Button("Reset") {
                        draftName = ""
                        identityMap.setDisplayName(nil, for: canonicalSpeaker)
                    }
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                }

                Spacer(minLength: 4)

                Button {
                    cancelAndDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .help("Cancel rename (Esc)")
            }

            if !mergedSources.isEmpty {
                HStack(spacing: 6) {
                    Text("Also includes:")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    ForEach(mergedSources, id: \.rawValue) { source in
                        Button {
                            identityMap.unmerge(source)
                        } label: {
                            HStack(spacing: 3) {
                                Text(SpeakerIdentityMap.defaultDisplayName(for: source))
                                Image(systemName: "xmark.circle.fill")
                                    .imageScale(.small)
                            }
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Unmerge \(SpeakerIdentityMap.defaultDisplayName(for: source))")
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(accent.opacity(0.06))
        .onAppear {
            syncDraftFromMap()
            DispatchQueue.main.async {
                isTextFieldFocused = true
            }
        }
        .onChange(of: speaker) { _, _ in
            syncDraftFromMap()
            DispatchQueue.main.async {
                isTextFieldFocused = true
            }
        }
    }

    private func syncDraftFromMap() {
        isSyncingDraft = true
        let existing = identityMap.customDisplayName(for: canonicalSpeaker)
        initialCustomName = existing
        draftName = existing ?? ""
        DispatchQueue.main.async {
            isSyncingDraft = false
        }
    }

    private func cancelAndDismiss() {
        identityMap.setDisplayName(initialCustomName, for: canonicalSpeaker)
        onDismiss()
    }
}

/// Popover listing every detected canonical speaker for quick live renaming,
/// merging split/recovered speaker IDs, and unmerging/resetting.
@MainActor
public struct SpeakerDirectoryPopoverView: View {
    public var availableSpeakers: [SpeakerID]
    @Binding public var identityMap: SpeakerIdentityMap

    public init(
        availableSpeakers: [SpeakerID],
        identityMap: Binding<SpeakerIdentityMap>
    ) {
        self.availableSpeakers = availableSpeakers
        self._identityMap = identityMap
    }

    private var canonicalSpeakers: [SpeakerID] {
        identityMap.canonicalSpeakerIDs(from: availableSpeakers)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Speakers", systemImage: "person.2")
                    .font(.headline)
                Spacer()
                if !identityMap.isEmpty {
                    Button("Reset All") {
                        identityMap.resetAll()
                    }
                    .controlSize(.small)
                }
            }

            if canonicalSpeakers.isEmpty {
                Text("No attributed speakers detected yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Rename speakers live as audio transcribes, or merge split IDs that belong to the same person.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 10) {
                    ForEach(canonicalSpeakers, id: \.rawValue) { speaker in
                        speakerRow(speaker)
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 360)
    }

    private func speakerRow(_ speaker: SpeakerID) -> some View {
        let accent = LiveTranscriptTurn.speakerAccentColor(for: speaker)
        let defaultLabel = SpeakerIdentityMap.defaultDisplayName(for: speaker)
        let mergedSources = identityMap.mergedSourceIDs(for: speaker)
        let otherSpeakers = canonicalSpeakers.filter { $0 != speaker }
        let nameBinding = Binding<String>(
            get: { identityMap.customDisplayName(for: speaker) ?? "" },
            set: { identityMap.setDisplayName($0, for: speaker) }
        )

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Circle()
                    .fill(accent)
                    .frame(width: 9, height: 9)

                TextField(defaultLabel, text: nameBinding)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout)

                if !otherSpeakers.isEmpty {
                    Menu {
                        ForEach(otherSpeakers, id: \.rawValue) { target in
                            Button {
                                identityMap.merge(speaker, into: target)
                            } label: {
                                Text("Same as \(identityMap.displayName(for: target))")
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.triangle.merge")
                    }
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Merge \(defaultLabel) into another speaker")
                }

                if identityMap.customDisplayName(for: speaker) != nil {
                    Button {
                        identityMap.setDisplayName(nil, for: speaker)
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .buttonStyle(.borderless)
                    .help("Revert to \(defaultLabel)")
                }
            }

            if identityMap.customDisplayName(for: speaker) != nil || !mergedSources.isEmpty {
                HStack(spacing: 6) {
                    Text(defaultLabel)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    ForEach(mergedSources, id: \.rawValue) { source in
                        Button {
                            identityMap.unmerge(source)
                        } label: {
                            HStack(spacing: 3) {
                                Text("+\(SpeakerIdentityMap.defaultDisplayName(for: source))")
                                Image(systemName: "xmark.circle.fill")
                                    .imageScale(.small)
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Unmerge \(SpeakerIdentityMap.defaultDisplayName(for: source))")
                    }
                }
                .padding(.leading, 17)
            }
        }
    }
}
