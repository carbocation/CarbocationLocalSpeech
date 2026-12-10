import CarbocationLocalSpeech
import SwiftUI

@MainActor
public struct SpeechPipelinePickerView: View {
    private let library: SpeechModelLibrary
    @Binding private var selectionStorageValue: String
    private let title: String
    private let confirmTitle: String
    private let confirmDisabled: Bool
    private let showsHeader: Bool
    private let showsConfirmationFooter: Bool
    private let collapsesDiarizationDefaults: Bool
    private let systemOptions: [SpeechSystemModelOption]
    private let fluidAudioOptions: [SpeechSystemModelOption]
    private let curatedCatalog: [CuratedSpeechModel]
    private let diarizationOptions: [DiarizationModelOption]
    private let labelPolicy: SpeechModelPickerLabelPolicy
    private let physicalMemoryBytes: UInt64
    private let onSelectionConfirmed: @MainActor (SpeechPipelineSelection) -> Void
    private let onDeleteModel: (@MainActor (InstalledSpeechModel) async throws -> SpeechModelDeleteResult)?
    private let onDownloadCuratedModel: ((CuratedSpeechModel) -> Void)?
    private let onImportRequested: (() -> Void)?
    private let onCustomURLRequested: (() -> Void)?
    private let onLibraryChanged: @MainActor (SpeechModelLibrarySnapshot) -> Void
    private let activeProviderInstall: SpeechProviderInstallProgress?
    private let fluidAudioModelsDirectory: URL?
    private let onInstallProviderModel: ((SpeechSystemModelOption) -> Void)?
    private let onCancelProviderModelInstall: ((SpeechSystemModelOption) -> Void)?
    private let onDeleteProviderModel: (@MainActor (SpeechSystemModelOption) async throws -> Void)?
    private let onRefreshProviderModels: (@MainActor () async -> Void)?
    @State private var isDiarizationExpanded: Bool

    public init(
        library: SpeechModelLibrary,
        selectionStorageValue: Binding<String>,
        title: String = "Choose a Speech Pipeline",
        confirmTitle: String = "Use Selected Pipeline",
        confirmDisabled: Bool = false,
        showsHeader: Bool = true,
        showsConfirmationFooter: Bool = true,
        collapsesDiarizationDefaults: Bool = false,
        systemOptions: [SpeechSystemModelOption] = [],
        fluidAudioOptions: [SpeechSystemModelOption] = [],
        curatedCatalog: [CuratedSpeechModel] = CuratedSpeechModelCatalog.all,
        diarizationOptions: [DiarizationModelOption] = DiarizationModelCatalog.all,
        labelPolicy: SpeechModelPickerLabelPolicy = .default,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        activeProviderInstall: SpeechProviderInstallProgress? = nil,
        fluidAudioModelsDirectory: URL? = nil,
        onSelectionConfirmed: @escaping @MainActor (SpeechPipelineSelection) -> Void = { _ in },
        onDeleteModel: (@MainActor (InstalledSpeechModel) async throws -> SpeechModelDeleteResult)? = nil,
        onDownloadCuratedModel: ((CuratedSpeechModel) -> Void)? = nil,
        onImportRequested: (() -> Void)? = nil,
        onCustomURLRequested: (() -> Void)? = nil,
        onLibraryChanged: @escaping @MainActor (SpeechModelLibrarySnapshot) -> Void = { _ in },
        onInstallProviderModel: ((SpeechSystemModelOption) -> Void)? = nil,
        onCancelProviderModelInstall: ((SpeechSystemModelOption) -> Void)? = nil,
        onDeleteProviderModel: (@MainActor (SpeechSystemModelOption) async throws -> Void)? = nil,
        onRefreshProviderModels: (@MainActor () async -> Void)? = nil
    ) {
        self.library = library
        self._selectionStorageValue = selectionStorageValue
        self.title = title
        self.confirmTitle = confirmTitle
        self.confirmDisabled = confirmDisabled
        self.showsHeader = showsHeader
        self.showsConfirmationFooter = showsConfirmationFooter
        self.collapsesDiarizationDefaults = collapsesDiarizationDefaults
        self._isDiarizationExpanded = State(initialValue: !collapsesDiarizationDefaults)
        self.systemOptions = systemOptions
        self.fluidAudioOptions = fluidAudioOptions
        self.curatedCatalog = curatedCatalog
        self.diarizationOptions = diarizationOptions
        self.labelPolicy = labelPolicy
        self.physicalMemoryBytes = physicalMemoryBytes
        self.activeProviderInstall = activeProviderInstall
        self.fluidAudioModelsDirectory = fluidAudioModelsDirectory
        self.onSelectionConfirmed = onSelectionConfirmed
        self.onDeleteModel = onDeleteModel
        self.onDownloadCuratedModel = onDownloadCuratedModel
        self.onImportRequested = onImportRequested
        self.onCustomURLRequested = onCustomURLRequested
        self.onLibraryChanged = onLibraryChanged
        self.onInstallProviderModel = onInstallProviderModel
        self.onCancelProviderModelInstall = onCancelProviderModelInstall
        self.onDeleteProviderModel = onDeleteProviderModel
        self.onRefreshProviderModels = onRefreshProviderModels
    }

    private var pipelineSelection: SpeechPipelineSelection? {
        SpeechPipelineSelection(storageValue: selectionStorageValue)
    }

    private var transcriptionBinding: Binding<String> {
        Binding {
            pipelineSelection?.transcription.storageValue
                ?? SpeechModelSelection(storageValue: selectionStorageValue)?.storageValue
                ?? ""
        } set: { newValue in
            guard let transcription = SpeechModelSelection(storageValue: newValue) else {
                selectionStorageValue = newValue
                return
            }
            updatePipeline(transcription: transcription)
        }
    }

    private var diarizationDefaultsEditor: SpeechPipelineDiarizationDefaultsEditor {
        SpeechPipelineDiarizationDefaultsEditor(
            selection: pipelineSelection?.diarization ?? .off,
            defaultFileSelection: defaultFileSelection,
            defaultStreamingSelection: defaultStreamingSelection
        )
    }

    private var fileDiarizationBinding: Binding<String> {
        Binding {
            diarizationDefaultsEditor.fileSelection?.storageValue ?? ""
        } set: { newValue in
            guard let selection = DiarizationModelSelection(storageValue: newValue) else {
                return
            }
            updatePipeline(diarization: diarizationDefaultsEditor.settingFileSelection(selection))
        }
    }

    private var streamingDiarizationBinding: Binding<String> {
        Binding {
            diarizationDefaultsEditor.streamingSelection?.storageValue ?? ""
        } set: { newValue in
            guard let selection = DiarizationModelSelection(storageValue: newValue) else {
                return
            }
            updatePipeline(diarization: diarizationDefaultsEditor.settingStreamingSelection(selection))
        }
    }

    private var fileOptions: [DiarizationModelOption] {
        diarizationOptions.filter(\.capabilities.supportsFileDiarization)
    }

    private var streamingOptions: [DiarizationModelOption] {
        diarizationOptions.filter(\.capabilities.supportsStreamingDiarization)
    }

    private var defaultFileSelection: DiarizationModelSelection? {
        fileOptions.first { $0.selection == DiarizationModelCatalog.defaultFile.selection }?.selection
            ?? fileOptions.first?.selection
    }

    private var defaultStreamingSelection: DiarizationModelSelection? {
        streamingOptions.first { $0.selection == DiarizationModelCatalog.defaultStreaming.selection }?.selection
            ?? streamingOptions.first?.selection
    }

    public var body: some View {
        VStack(spacing: 0) {
            if showsHeader {
                header
                Divider()
            }
            SpeechModelLibraryPickerView(
                library: library,
                selectionStorageValue: transcriptionBinding,
                title: "Transcription Provider",
                confirmDisabled: confirmDisabled,
                showsHeader: false,
                showsConfirmationFooter: false,
                systemOptions: systemOptions,
                fluidAudioOptions: fluidAudioOptions,
                curatedCatalog: curatedCatalog,
                labelPolicy: labelPolicy,
                physicalMemoryBytes: physicalMemoryBytes,
                activeProviderInstall: activeProviderInstall,
                fluidAudioModelsDirectory: fluidAudioModelsDirectory,
                onDeleteModel: onDeleteModel,
                onDownloadCuratedModel: onDownloadCuratedModel,
                onImportRequested: onImportRequested,
                onCustomURLRequested: onCustomURLRequested,
                onLibraryChanged: onLibraryChanged,
                onInstallProviderModel: onInstallProviderModel,
                onCancelProviderModelInstall: onCancelProviderModelInstall,
                onDeleteProviderModel: onDeleteProviderModel,
                onRefreshProviderModels: onRefreshProviderModels
            )
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .layoutPriority(1)
            Divider()
            diarizationSection
            if showsConfirmationFooter {
                Divider()
                footer
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
        .clipped()
        .onAppear {
            normalizePipelineStorage()
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.badge.mic")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.title3.bold())
                Text("Choose a required transcription provider and default speaker diarization models.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    private var diarizationSection: some View {
        Group {
            if collapsesDiarizationDefaults {
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            isDiarizationExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isDiarizationExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 10)
                            Label("Diarization Models", systemImage: "person.2.wave.2")
                                .font(.subheadline.weight(.semibold))
                            Spacer(minLength: 4)
                            if !isDiarizationExpanded {
                                Text(compactDiarizationSummary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if isDiarizationExpanded {
                        VStack(alignment: .leading, spacing: 10) {
                            diarizationPickers
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Diarization Defaults")
                        .font(.headline)

                    diarizationPickers
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private var diarizationPickers: some View {
        diarizationDefaultPicker(
            title: "File diarization",
            unavailableMessage: "No file diarization models are available.",
            selection: fileDiarizationBinding,
            options: fileOptions
        )

        diarizationDefaultPicker(
            title: "Live diarization",
            unavailableMessage: "No live diarization models are available.",
            selection: streamingDiarizationBinding,
            options: streamingOptions
        )
    }

    private var compactDiarizationSummary: String {
        let streamingName = streamingOptions.first {
            $0.selection.storageValue == streamingDiarizationBinding.wrappedValue
        }?.displayName
        if let streamingName {
            return streamingName
                .replacingOccurrences(of: "FluidAudio streaming ", with: "")
                .replacingOccurrences(of: "FluidAudio ", with: "")
        }
        return "Default"
    }

    private func diarizationDefaultPicker(
        title: String,
        unavailableMessage: String,
        selection: Binding<String>,
        options: [DiarizationModelOption]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if options.isEmpty {
                Label(unavailableMessage, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                diarizationModelPicker(
                    title: title,
                    selection: selection,
                    options: options
                )
            }
        }
    }

    private func diarizationModelPicker(
        title: String,
        selection: Binding<String>,
        options: [DiarizationModelOption]
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if collapsesDiarizationDefaults {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Picker(title, selection: selection) {
                    ForEach(options) { option in
                        Text(option.displayName).tag(option.selection.storageValue)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 10) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .frame(width: 112, alignment: .leading)

                    Picker(title, selection: selection) {
                        ForEach(options) { option in
                            Text(option.displayName).tag(option.selection.storageValue)
                        }
                    }
                    .labelsHidden()
                }
            }

            if let option = options.first(where: { $0.selection.storageValue == selection.wrappedValue }) {
                Label(option.subtitle, systemImage: option.systemImageName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footer: some View {
        HStack {
            if let pipelineSelection {
                Label(summary(for: pipelineSelection), systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Label("Select a transcription provider", systemImage: "circle")
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(confirmTitle) {
                if let pipelineSelection {
                    onSelectionConfirmed(pipelineSelection)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(pipelineSelection == nil || confirmDisabled)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func updatePipeline(
        transcription: SpeechModelSelection? = nil,
        diarization: SpeechDiarizationSelection? = nil
    ) {
        guard let resolvedTranscription = transcription
            ?? pipelineSelection?.transcription
            ?? SpeechModelSelection(storageValue: selectionStorageValue)
        else {
            return
        }

        let resolvedDiarization = diarization ?? pipelineSelection?.diarization ?? .off
        selectionStorageValue = SpeechPipelineSelection(
            transcription: resolvedTranscription,
            diarization: resolvedDiarization
        ).storageValue
    }

    private func normalizePipelineStorage() {
        guard let pipelineSelection else {
            return
        }
        selectionStorageValue = SpeechPipelineSelection(
            transcription: pipelineSelection.transcription,
            diarization: diarizationDefaultsEditor.normalizedSelection
        ).storageValue
    }

    private func summary(for pipelineSelection: SpeechPipelineSelection) -> String {
        let hasFileDiarization = pipelineSelection.diarization.file != nil
        let hasStreamingDiarization = pipelineSelection.diarization.streaming != nil

        switch (hasFileDiarization, hasStreamingDiarization) {
        case (true, true):
            return "Transcription with file and live diarization defaults"
        case (false, true):
            return "Transcription with live diarization default"
        case (true, false):
            return "Transcription with file diarization default"
        case (false, false):
            return "Transcription provider selected"
        }
    }
}

struct SpeechPipelineDiarizationDefaultsEditor {
    var selection: SpeechDiarizationSelection
    var defaultFileSelection: DiarizationModelSelection?
    var defaultStreamingSelection: DiarizationModelSelection?

    var fileSelection: DiarizationModelSelection? {
        selection.file ?? defaultFileSelection
    }

    var streamingSelection: DiarizationModelSelection? {
        selection.streaming ?? defaultStreamingSelection
    }

    var normalizedSelection: SpeechDiarizationSelection {
        SpeechDiarizationSelection(
            file: fileSelection,
            streaming: streamingSelection
        )
    }

    func settingFileSelection(_ fileSelection: DiarizationModelSelection) -> SpeechDiarizationSelection {
        SpeechDiarizationSelection(
            file: fileSelection,
            streaming: streamingSelection
        )
    }

    func settingStreamingSelection(_ streamingSelection: DiarizationModelSelection) -> SpeechDiarizationSelection {
        SpeechDiarizationSelection(
            file: fileSelection,
            streaming: streamingSelection
        )
    }
}
