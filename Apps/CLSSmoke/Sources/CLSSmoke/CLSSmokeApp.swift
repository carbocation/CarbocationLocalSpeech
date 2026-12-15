import CarbocationLocalSpeech
import CarbocationDiarizationRuntime
import CarbocationLocalSpeechRuntime
import CarbocationLocalSpeechUI
import CarbocationWhisperRuntime
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

private enum CLSSmokeConsoleDiagnostics {
    static func log(_ message: String) {
        NSLog("%@", "[CLSSmokeDiagnostics] \(message)")
    }
}

private final class CLSSmokeInstallProgressThrottler: @unchecked Sendable {
    private let lock = NSLock()
    private let minimumInterval: TimeInterval
    private var lastEmitDate = Date.distantPast
    private var lastPhase: SpeechProviderInstallPhase?

    init(minimumInterval: TimeInterval = 0.08) {
        self.minimumInterval = minimumInterval
    }

    func shouldEmit(_ progress: SpeechProviderInstallProgress) -> Bool {
        let now = Date()
        lock.lock()
        defer { lock.unlock() }

        let phaseChanged = lastPhase != progress.phase
        let isTerminal = progress.phase == .finished || progress.fractionCompleted >= 1.0 || progress.fractionCompleted <= 0.0
        let intervalElapsed = now.timeIntervalSince(lastEmitDate) >= minimumInterval
        guard phaseChanged || isTerminal || intervalElapsed else {
            return false
        }

        lastPhase = progress.phase
        lastEmitDate = now
        return true
    }
}

private final class CLSSmokeLiveDiagnosticsState {
    var eventDescriptions: [String] = []
    var eventCount = 0
    var lastEventDisplayUpdateDate = Date.distantPast
    var transcriptSnapshot = LiveTranscriptDebugSnapshot()
    var lastTranscriptDisplayUpdateDate = Date.distantPast
    var lastSummaryLogDate = Date.distantPast
    var lastSegmentCount = 0
    var hasLoggedEventCap = false
    var hasReceivedSpeakerAttributedSnapshot = false
    var latestRawTranscript: Transcript?
    var latestAttributedTranscript: Transcript?
    var latestDiarization: DiarizationResult?
    var latestDiarizationStatus: SpeechAnalysisDiarizationStatus = .notRequested
    var completedAnalysisResult: SpeechAnalysisResult?
    var archivedSegments: [TranscriptSegment] = []
    var archivedDurationOffset: TimeInterval = 0
    var persistedSessionID: UUID?
    var persistedSessionCreatedAt: Date?
    var persistedSourceKind: SpeechSessionSourceKind = .liveMicrophone
    var persistedTranscriptionModelName: String?
    var persistedTranscriptionSelection: String?
    var persistedDiarizationModelName: String?
    var persistedDiarizationSelection: String?
    var persistedAudioFilename: String?
    var persistedAudioIndex = 0
    var hasPersistedSession = false
    var autosaveDirty = false

    func reset() {
        eventDescriptions.removeAll(keepingCapacity: true)
        eventCount = 0
        lastEventDisplayUpdateDate = Date.distantPast
        transcriptSnapshot = LiveTranscriptDebugSnapshot()
        lastTranscriptDisplayUpdateDate = Date.distantPast
        lastSummaryLogDate = Date.distantPast
        lastSegmentCount = 0
        hasLoggedEventCap = false
        hasReceivedSpeakerAttributedSnapshot = false
        latestRawTranscript = nil
        latestAttributedTranscript = nil
        latestDiarization = nil
        latestDiarizationStatus = .notRequested
        completedAnalysisResult = nil
        archivedSegments.removeAll(keepingCapacity: true)
        archivedDurationOffset = 0
        persistedSessionID = nil
        persistedSessionCreatedAt = nil
        persistedSourceKind = .liveMicrophone
        persistedTranscriptionModelName = nil
        persistedTranscriptionSelection = nil
        persistedDiarizationModelName = nil
        persistedDiarizationSelection = nil
        persistedAudioFilename = nil
        persistedAudioIndex = 0
        hasPersistedSession = false
        autosaveDirty = false
    }

    func archiveCurrentTranscriptForInputSwitch() {
        let currentSegments = combinedDisplaySegments()
        if !currentSegments.isEmpty {
            archivedSegments = currentSegments
            let maxEnd = currentSegments.map(\.endTime).max() ?? 0
            archivedDurationOffset = max(archivedDurationOffset, maxEnd)
        }
        latestRawTranscript = nil
        latestAttributedTranscript = nil
        completedAnalysisResult = nil
    }

    func combinedDisplaySegments() -> [TranscriptSegment] {
        let active = (latestAttributedTranscript ?? latestRawTranscript)?.segments ?? []
        guard !archivedSegments.isEmpty else { return active }
        guard !active.isEmpty else { return archivedSegments }
        let offset = archivedDurationOffset
        let shifted = active.map { segment in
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
                        confidence: word.confidence,
                        speaker: word.speaker
                    )
                },
                speaker: segment.speaker,
                confidence: segment.confidence
            )
        }
        return archivedSegments + shifted
    }

    func makeAnalysisResultForPersistence() -> SpeechAnalysisResult? {
        if let completed = completedAnalysisResult, archivedSegments.isEmpty {
            return completed
        }

        let segments = combinedDisplaySegments()
        let hasText = segments.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard hasText || persistedAudioFilename != nil else {
            return nil
        }

        let template = latestAttributedTranscript ?? latestRawTranscript ?? completedAnalysisResult?.transcript
        let duration = max(
            segments.map(\.endTime).max() ?? 0,
            transcriptSnapshot.processedDuration ?? 0,
            latestDiarization?.duration ?? 0
        )
        let mergedTranscript = Transcript(
            segments: segments,
            language: template?.language,
            duration: duration > 0 ? duration : nil,
            backend: template?.backend
        )
        let hasSpeakers = segments.contains { $0.speaker != nil || $0.words.contains { $0.speaker != nil } }
        let attributed = (hasSpeakers || latestAttributedTranscript != nil) ? mergedTranscript : nil
        return SpeechAnalysisResult(
            transcript: mergedTranscript,
            diarization: latestDiarization,
            speakerAttributedTranscript: attributed,
            diarizationStatus: latestDiarizationStatus
        )
    }
}

#if os(macOS)
private final class CLSSmokeHangSampler {
    private let monitorQueue = DispatchQueue(label: "CLSSmoke.HangSampler", qos: .utility)
    private var heartbeatTimer: DispatchSourceTimer?
    private var monitorTimer: DispatchSourceTimer?
    private var lastMainHeartbeat = CFAbsoluteTimeGetCurrent()
    private var isSampling = false
    private var lastSampleDate = Date.distantPast

    private let stallThreshold: TimeInterval = 5
    private let sampleCooldown: TimeInterval = 20
    private let sampleDurationSeconds = 5
    private let sampleIntervalMilliseconds = 20

    func start() {
        CLSSmokeConsoleDiagnostics.log(
            "hangSampler started pid=\(ProcessInfo.processInfo.processIdentifier) stallThresholdSeconds=\(stallThreshold)"
        )

        let heartbeatTimer = DispatchSource.makeTimerSource(queue: .main)
        heartbeatTimer.schedule(deadline: .now(), repeating: .milliseconds(500))
        heartbeatTimer.setEventHandler { [weak self] in
            let now = CFAbsoluteTimeGetCurrent()
            self?.monitorQueue.async {
                self?.lastMainHeartbeat = now
            }
        }
        heartbeatTimer.resume()
        self.heartbeatTimer = heartbeatTimer

        let monitorTimer = DispatchSource.makeTimerSource(queue: monitorQueue)
        monitorTimer.schedule(deadline: .now() + 2, repeating: .seconds(2))
        monitorTimer.setEventHandler { [weak self] in
            self?.checkForStall()
        }
        monitorTimer.resume()
        self.monitorTimer = monitorTimer
    }

    func stop() {
        heartbeatTimer?.cancel()
        monitorTimer?.cancel()
        heartbeatTimer = nil
        monitorTimer = nil
    }

    private func checkForStall() {
        let staleSeconds = CFAbsoluteTimeGetCurrent() - lastMainHeartbeat
        guard staleSeconds >= stallThreshold else { return }
        guard !isSampling else { return }
        guard Date().timeIntervalSince(lastSampleDate) >= sampleCooldown else { return }

        isSampling = true
        lastSampleDate = Date()
        writeSample(staleSeconds: staleSeconds)
        isSampling = false
    }

    private func writeSample(staleSeconds: TimeInterval) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let fileURL = URL(fileURLWithPath: "/tmp/CLSSmoke-hang-\(pid)-\(Int(Date().timeIntervalSince1970)).sample.txt")
        CLSSmokeConsoleDiagnostics.log(
            "hangSampler detectedMainThreadStall staleSeconds=\(Self.format(staleSeconds)) sampleFile=\(fileURL.path)"
        )

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        process.arguments = [
            "\(pid)",
            "\(sampleDurationSeconds)",
            "\(sampleIntervalMilliseconds)",
            "-mayDie",
            "-fullPaths",
            "-file",
            fileURL.path
        ]

        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe

        do {
            try process.run()
            process.waitUntilExit()
            let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: outputData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            CLSSmokeConsoleDiagnostics.log(
                "hangSampler sampleFinished status=\(process.terminationStatus) sampleFile=\(fileURL.path) output=\(output)"
            )
        } catch {
            CLSSmokeConsoleDiagnostics.log(
                "hangSampler sampleFailed sampleFile=\(fileURL.path) error=\(error)"
            )
        }
    }

    private static func format(_ value: TimeInterval) -> String {
        String(format: "%.1f", value)
    }
}
#endif

#if os(macOS)
@MainActor
private final class CLSSmokeAppDelegate: NSObject, NSApplicationDelegate {
    private let hangSampler = CLSSmokeHangSampler()

    func applicationDidFinishLaunching(_ notification: Notification) {
        hangSampler.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        hangSampler.stop()
    }
}
#endif

@main
private struct CLSSmokeApp: App {
#if os(macOS)
    @NSApplicationDelegateAdaptor(CLSSmokeAppDelegate.self) private var appDelegate
#endif

    var body: some Scene {
        WindowGroup("CLSSmoke") {
            CLSSmokeRootView()
        }
#if os(macOS)
        .defaultSize(width: 1140, height: 740)
        .windowToolbarStyle(.unified)
#endif
    }
}

private enum CLSSmokePlatformColor {
    static var windowBackground: Color {
#if os(macOS)
        Color(nsColor: .windowBackgroundColor)
#elseif canImport(UIKit)
        Color(uiColor: .systemBackground)
#else
        Color.clear
#endif
    }

    static var controlBackground: Color {
#if os(macOS)
        Color(nsColor: .controlBackgroundColor)
#elseif canImport(UIKit)
        Color(uiColor: .secondarySystemBackground)
#else
        Color.clear
#endif
    }

    static var textBackground: Color {
#if os(macOS)
        Color(nsColor: .textBackgroundColor)
#elseif canImport(UIKit)
        Color(uiColor: .secondarySystemBackground)
#else
        Color.clear
#endif
    }
}

private struct CLSSmokePlatformCheckboxToggleStyle: ViewModifier {
    func body(content: Content) -> some View {
#if os(macOS)
        content.toggleStyle(.checkbox)
#else
        content
#endif
    }
}

@MainActor
private struct CLSSmokeRootView: View {
    @AppStorage("CLSSmoke.selectedSpeechModelSelection") private var selectionStorageValue = SpeechSystemModelID.appleSpeech.rawValue
    @AppStorage("CLSSmoke.vadMode") private var vadModeStorageValue = CLSSmokeVADMode.automatic.rawValue
    @AppStorage("CLSSmoke.vadSensitivity") private var vadSensitivityStorageValue = CLSSmokeVADSensitivity.medium.rawValue
    @AppStorage("CLSSmoke.streamingSpeed") private var streamingSpeedStorageValue = CLSSmokeStreamingSpeed.balanced.rawValue
    @AppStorage("CLSSmoke.liveInput") private var liveInputStorageValue = CLSSmokeLiveInput.microphone.rawValue
    @AppStorage("CLSSmoke.enableMeetingVoiceProcessing") private var enableMeetingVoiceProcessing = true
    @AppStorage("CLSSmoke.recordLiveAudio") private var recordLiveAudio = false
    @AppStorage("CLSSmoke.useLiveDiarization") private var useLiveDiarization = false
    @AppStorage("CLSSmoke.useFileDiarization") private var useFileDiarization = false
    @AppStorage("CLSSmoke.fileDiarizationSpeakerCountMode") private var fileDiarizationSpeakerCountModeStorageValue = CLSSmokeDiarizationSpeakerCountMode.automatic.rawValue
    @AppStorage("CLSSmoke.fileDiarizationExactSpeakerCount") private var fileDiarizationExactSpeakerCount = 2
    @AppStorage("CLSSmoke.fileDiarizationMinimumSpeakerCount") private var fileDiarizationMinimumSpeakerCount = 2
    @AppStorage("CLSSmoke.fileDiarizationMaximumSpeakerCount") private var fileDiarizationMaximumSpeakerCount = 8
    @AppStorage("CLSSmoke.werReferenceText") private var werReferenceText = ""
    @State private var systemOptions: [SpeechSystemModelOption] = []
    @State private var librarySnapshot = SpeechModelLibrarySnapshot.empty
    @State private var visibleEventDescriptions: [String] = []
    @State private var visibleEventDescriptionTotalCount = 0
    @State private var visibleTranscriptSnapshot = LiveTranscriptDebugSnapshot()
    @State private var microphoneStatus = MicrophonePermissionHelper.authorizationStatus()
    @State private var loadedInfo: LocalSpeechLoadedModelInfo?
    @State private var loadedStreamingDiarizerSelection: DiarizationModelSelection?
    @State private var sidebarProviderInstall: SpeechProviderInstallProgress?
    @State private var sidebarProviderInstallTask: Task<Void, Never>?
    @State private var liveLoadProgress: SpeechProviderInstallProgress?
    @State private var fileLoadProgress: SpeechProviderInstallProgress?
    @State private var statusMessage = "Select a provider, then start listening."
    @State private var statusTone = CLSSmokeStatusTone.secondary
    @State private var isStarting = false
    @State private var isListening = false
    @State private var activeListeningInput: CLSSmokeLiveInput?
    @State private var audioInputMonitorStore = AudioInputMonitorStore()
    @State private var meetingMicrophoneMonitorStore = AudioInputMonitorStore()
    @State private var meetingSystemAudioMonitorStore = AudioInputMonitorStore()
    @State private var captureSession: (any AudioCapturing)?
    @State private var transcriptionTask: Task<Void, Never>?
    @State private var activeSessionID: UUID?
    @State private var activeRecordingURL: URL?
    @State private var transcriptDisplayRefreshTask: Task<Void, Never>?
    @State private var lastLoggedAudioLevelTime: TimeInterval?
    @State private var lastLoggedVoiceActivityTime: TimeInterval?
    @State private var lastLoggedVoiceActivityState: VoiceActivityState?
    @State private var lastLoggedProgressDuration: TimeInterval?
    @State private var lastTranscriptProgressDuration: TimeInterval?
    @State private var lastDiarizationDiagnosticMessage: String?
    @State private var selectedFileURL: URL?
    @State private var scopedFileAccessURL: URL?
    @State private var fileTranscript: Transcript?
    @State private var fileAnalysisResult: SpeechAnalysisResult?
    @State private var fileProcessingDuration: TimeInterval?
    @State private var fileTranscriptionExportDocument: CLSSmokeTranscriptionExportDocument?
    @State private var fileTranscriptionExportDefaultFilename = "transcription-export.zip"
    @State private var showFileTranscriptionExporter = false
    @State private var fileStatusMessage = "Pick or drop an audio or movie file."
    @State private var fileStatusTone = CLSSmokeStatusTone.secondary
    @State private var isFileDropTargeted = false
    @State private var showAudioFileImporter = false
    @State private var isFileTranscribing = false
    @State private var fileTranscriptionTask: Task<Void, Never>?
    @State private var activeFileTranscriptionID: UUID?
    @State private var werHypotheses: [CLSSmokeWERApproach: String] = [:]
    @State private var werReports: [CLSSmokeWERApproach: CLSSmokeWERReport] = [:]
    @State private var modelBenchmarkRuns: [CLSSmokeModelBenchmarkRun] = []
    @State private var werReferenceWordCount = 0
    @State private var currentTranscriptWERReport: CLSSmokeWERReport?
    @State private var lastCurrentTranscriptWERUpdateDate = Date.distantPast
    @State private var selectedWorkspaceTab = CLSSmokeWorkspaceTab.live
    @State private var splitViewVisibility = NavigationSplitViewVisibility.all
    @State private var showLiveOptionsPopover = false
    @State private var showLiveLog = false
    @State private var showFileDiagnostics = false
    @State private var recentlyCopiedFileTranscript = false
    @State private var liveSpeakerIdentityMap = SpeakerIdentityMap()
    @State private var fileSpeakerIdentityMap = SpeakerIdentityMap()
    @State private var editingFileSpeaker: SpeakerID?
    @State private var showFileSpeakerDirectory = false
    @State private var liveDiagnostics = CLSSmokeLiveDiagnosticsState()
    @State private var savedSessionCount = 0
    @State private var historyRefreshToken = 0
    @State private var liveAutosaveTask: Task<Void, Never>?
    @State private var activePersistedFileSessionID: UUID?

    private let maximumRetainedEvents = 1_000
    private let retainedEventTrimBatchSize = 100
    private let visibleEventLineLimit = 50
    private let eventDisplayUpdateInterval: TimeInterval = 0.10
    private let transcriptDisplayUpdateInterval: TimeInterval = 0.05
    private let currentTranscriptWERUpdateInterval: TimeInterval = 1.0
    private let diagnosticLogThrottleInterval: TimeInterval = 1.0
    private let transcriptMetricThrottleInterval: TimeInterval = 1.0
    private let liveAutosaveDebounceNanoseconds: UInt64 = 4_000_000_000
    private static let diarizationSpeakerCountBounds = 1...16
    private static let supportedAudioFileExtensions: Set<String> = [
        "aac", "aif", "aiff", "caf", "flac", "m4a", "m4b", "m4p",
        "m4v", "mov", "mp3", "mp4", "wav", "wave"
    ]
    private static let supportedAudioFileTypes: [UTType] = {
        let base: [UTType] = [.audio, .movie]
        let dynamic = supportedAudioFileExtensions.compactMap { UTType(filenameExtension: $0) }
        return base + dynamic
    }()

    private let library = SpeechModelLibrary(
        root: SpeechModelStorage.modelsDirectory(appSupportFolderName: "CLSSmoke")
    )
    private let diarizationModelManager = FluidAudioDiarizationModelManager(
        modelsDirectory: SpeechModelStorage.diarizationModelsDirectory(appSupportFolderName: "CLSSmoke")
    )
    private let sessionStore = SpeechSessionStore(
        root: SpeechModelStorage.sessionsDirectory(appSupportFolderName: "CLSSmoke")
    )

    var body: some View {
        rootContent
            .task {
                refreshWERState()
                librarySnapshot = await library.refresh()
                systemOptions = await LocalSpeechEngine.providerModelOptions(locale: .current)
                await initializeSessionHistory()
            }
            .onDisappear {
                persistLiveSessionImmediately(status: .completed)
                cancelSidebarFluidAudioInstall(refreshAfter: false)
                cancelFileTranscription(updateStatus: false)
                stopListening()
                cancelDeferredTranscriptDisplayRefresh()
                releaseSelectedFileSecurityScope()
            }
#if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                persistLiveSessionImmediately(status: .completed)
            }
#endif
            .onChange(of: werReferenceText) {
                refreshWERState()
            }
            .onChange(of: liveSpeakerIdentityMap) { _, _ in
                if liveDiagnostics.persistedSessionID != nil {
                    persistLiveSessionImmediately(status: isListening ? .recording : .completed)
                }
            }
            .onChange(of: fileSpeakerIdentityMap) { _, newValue in
                guard let fileSessionID = activePersistedFileSessionID else { return }
                Task {
                    if (try? await sessionStore.updateSpeakerIdentityMap(id: fileSessionID, speakerIdentityMap: newValue)) != nil {
                        historyRefreshToken += 1
                    }
                }
            }
            .fileImporter(
                isPresented: $showAudioFileImporter,
                allowedContentTypes: Self.supportedAudioFileTypes
            ) { result in
                handleFileImportResult(result)
            }
            .fileExporter(
                isPresented: $showFileTranscriptionExporter,
                document: fileTranscriptionExportDocument,
                contentType: CLSSmokeTranscriptionExportDocument.contentType,
                defaultFilename: fileTranscriptionExportDefaultFilename
            ) { result in
                handleFileTranscriptionExportResult(result)
            }
    }

    @ViewBuilder
    private var rootContent: some View {
#if os(macOS)
        NavigationSplitView(columnVisibility: $splitViewVisibility) {
            speechProvidersSidebar
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 360)
        } detail: {
            workspaceDetail
                .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        Picker("Workspace", selection: $selectedWorkspaceTab) {
                            ForEach(CLSSmokeWorkspaceTab.desktopTabs) { tab in
                                Text(tabLabel(for: tab)).tag(tab)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }

                    ToolbarItem(placement: .automatic) {
                        if let providerName = toolbarProviderDisplayName {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(isListening ? Color.green : (isStarting || isFileTranscribing ? Color.accentColor : Color.secondary.opacity(0.45)))
                                    .frame(width: 7, height: 7)
                                Text(providerName)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .padding(.horizontal, 6)
                            .frame(maxWidth: 200)
                        }
                    }
                }
        }
        .frame(minWidth: 780, minHeight: 560)
#else
        TabView(selection: $selectedWorkspaceTab) {
            liveWorkspace
                .tabItem {
                    Label(CLSSmokeWorkspaceTab.live.displayName, systemImage: CLSSmokeWorkspaceTab.live.systemImageName)
                }
                .tag(CLSSmokeWorkspaceTab.live)

            fileWorkspace
                .tabItem {
                    Label(CLSSmokeWorkspaceTab.file.displayName, systemImage: CLSSmokeWorkspaceTab.file.systemImageName)
                }
                .tag(CLSSmokeWorkspaceTab.file)

            historyWorkspace
                .tabItem {
                    Label(CLSSmokeWorkspaceTab.history.displayName, systemImage: CLSSmokeWorkspaceTab.history.systemImageName)
                }
                .tag(CLSSmokeWorkspaceTab.history)

            werWorkspace
                .tabItem {
                    Label(CLSSmokeWorkspaceTab.benchmark.displayName, systemImage: CLSSmokeWorkspaceTab.benchmark.systemImageName)
                }
                .tag(CLSSmokeWorkspaceTab.benchmark)

            speechProvidersSidebar
                .tabItem {
                    Label("Models", systemImage: "shippingbox")
                }
                .tag(CLSSmokeWorkspaceTab.models)
        }
#endif
    }

    private var speechProvidersSidebar: some View {
        GeometryReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("Models")
                        .font(.headline)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                Divider()

                SpeechPipelinePickerView(
                    library: library,
                    selectionStorageValue: $selectionStorageValue,
                    title: "Speech Pipeline",
                    confirmTitle: confirmTitle,
                    confirmDisabled: isConfirmDisabled,
                    showsHeader: false,
                    showsConfirmationFooter: false,
                    collapsesDiarizationDefaults: true,
                    systemOptions: systemOptions,
                    activeProviderInstall: effectiveSidebarProviderInstall,
                    fluidAudioModelsDirectory: LocalSpeechEngine.fluidAudioModelsDirectory(),
                    onSelectionConfirmed: { selection in
                        startListening(with: selection)
                    },
                    onLibraryChanged: { snapshot in
                        librarySnapshot = snapshot
                    },
                    onInstallProviderModel: { option in
                        startSidebarFluidAudioInstall(for: option)
                    },
                    onCancelProviderModelInstall: { option in
                        cancelProviderInstall(for: option)
                    },
                    onDeleteProviderModel: { option in
                        try await deleteFluidAudioProviderModel(option)
                    },
                    onRefreshProviderModels: {
                        await refreshProviderOptions()
                    }
                )
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .layoutPriority(1)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var effectiveSidebarProviderInstall: SpeechProviderInstallProgress? {
        if let sidebarProviderInstall {
            return sidebarProviderInstall
        }
        if let liveLoadProgress, case .fluidAudio = liveLoadProgress.selection {
            return liveLoadProgress
        }
        if let fileLoadProgress, case .fluidAudio = fileLoadProgress.selection {
            return fileLoadProgress
        }
        return nil
    }

    private var selectedProviderDisplayName: String? {
        guard let selection = selectedSelection else { return nil }
        if let option = systemOptions.first(where: { $0.selection == selection }) {
            return option.displayName
        }
        switch selection {
        case .installed(let id):
            return librarySnapshot.model(id: id.uuidString)?.displayName
        case .fluidAudio(let id):
            return FluidAudioASRModelCatalog.descriptor(for: id).displayName
        case .system(.appleSpeech):
            return "Apple Speech"
        }
    }

    private var toolbarProviderDisplayName: String? {
        if isListening, let loadedInfo {
            return loadedInfo.displayName
        }
        return selectedProviderDisplayName
    }

    private var hasPendingModelChangeWhileListening: Bool {
        guard isListening, let loadedInfo, let selectedSelection else {
            return false
        }
        return loadedInfo.selection != selectedSelection
    }

    private var workspaceDetail: some View {
        VStack(spacing: 0) {
            switch selectedWorkspaceTab {
            case .live, .models:
                liveWorkspace
            case .file:
                fileWorkspace
            case .history:
                historyWorkspace
            case .benchmark:
                werWorkspace
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var historyWorkspace: some View {
        SpeechSessionHistoryView(
            store: sessionStore,
            activeSessionID: isListening ? liveDiagnostics.persistedSessionID : nil,
            refreshToken: historyRefreshToken,
            onExportSession: { session in
                prepareSessionExport(session)
            },
            onSessionsChanged: { updated in
                savedSessionCount = updated.count
            }
        )
    }

    private func tabLabel(for tab: CLSSmokeWorkspaceTab) -> String {
        if tab == .history, savedSessionCount > 0 {
            return "\(tab.displayName) (\(savedSessionCount))"
        }
        if tab == .benchmark, !modelBenchmarkRuns.isEmpty {
            return "\(tab.displayName) (\(modelBenchmarkRuns.count))"
        }
        return tab.displayName
    }

    private var confirmTitle: String {
        if isStarting {
            return "Starting..."
        }
        if isListening {
            return "Restart Listening"
        }
        return "Start Listening"
    }

    private var isConfirmDisabled: Bool {
        isStarting || isFileTranscribing || isForcedVADUnavailable || isSelectedLiveInputUnavailable
    }

    private var selectedPipelineSelection: SpeechPipelineSelection? {
        SpeechPipelineSelection(storageValue: selectionStorageValue)
    }

    private var selectedSelection: SpeechModelSelection? {
        selectedPipelineSelection?.transcription
    }

    private var selectedVADMode: CLSSmokeVADMode {
        CLSSmokeVADMode(rawValue: vadModeStorageValue) ?? .disabled
    }

    private var selectedVADSensitivity: CLSSmokeVADSensitivity {
        CLSSmokeVADSensitivity(rawValue: vadSensitivityStorageValue) ?? .medium
    }

    private var selectedFileDiarizationSpeakerCountMode: CLSSmokeDiarizationSpeakerCountMode {
        CLSSmokeDiarizationSpeakerCountMode(rawValue: fileDiarizationSpeakerCountModeStorageValue) ?? .automatic
    }

    private var selectedFileDiarizationExactSpeakerCount: Int {
        Self.clampedDiarizationSpeakerCount(fileDiarizationExactSpeakerCount)
    }

    private var selectedFileDiarizationSpeakerRange: (minimum: Int, maximum: Int) {
        let minimum = Self.clampedDiarizationSpeakerCount(fileDiarizationMinimumSpeakerCount)
        let maximum = max(minimum, Self.clampedDiarizationSpeakerCount(fileDiarizationMaximumSpeakerCount))
        return (minimum, maximum)
    }

    private var selectedFileDiarizationOptions: DiarizationOptions {
        switch selectedFileDiarizationSpeakerCountMode {
        case .automatic:
            return DiarizationOptions()
        case .exact:
            return DiarizationOptions(exactSpeakerCount: selectedFileDiarizationExactSpeakerCount)
        case .range:
            let range = selectedFileDiarizationSpeakerRange
            return DiarizationOptions(
                minimumSpeakerCount: range.minimum,
                maximumSpeakerCount: range.maximum
            )
        }
    }

    private var selectedLiveInput: CLSSmokeLiveInput {
        let input = CLSSmokeLiveInput(rawValue: liveInputStorageValue) ?? .microphone
#if os(macOS)
        return input
#else
        return input.requiresSystemAudio ? .microphone : input
#endif
    }

    private var vadModeBinding: Binding<CLSSmokeVADMode> {
        Binding(
            get: { selectedVADMode },
            set: { vadModeStorageValue = $0.rawValue }
        )
    }

    private var vadSensitivityBinding: Binding<CLSSmokeVADSensitivity> {
        Binding(
            get: { selectedVADSensitivity },
            set: { vadSensitivityStorageValue = $0.rawValue }
        )
    }

    private var fileDiarizationSpeakerCountModeBinding: Binding<CLSSmokeDiarizationSpeakerCountMode> {
        Binding(
            get: { selectedFileDiarizationSpeakerCountMode },
            set: { fileDiarizationSpeakerCountModeStorageValue = $0.rawValue }
        )
    }

    private var fileDiarizationExactSpeakerCountBinding: Binding<Int> {
        Binding(
            get: { selectedFileDiarizationExactSpeakerCount },
            set: { fileDiarizationExactSpeakerCount = Self.clampedDiarizationSpeakerCount($0) }
        )
    }

    private var fileDiarizationMinimumSpeakerCountBinding: Binding<Int> {
        Binding(
            get: { selectedFileDiarizationSpeakerRange.minimum },
            set: { newValue in
                let count = Self.clampedDiarizationSpeakerCount(newValue)
                fileDiarizationMinimumSpeakerCount = count
                if fileDiarizationMaximumSpeakerCount < count {
                    fileDiarizationMaximumSpeakerCount = count
                }
            }
        )
    }

    private var fileDiarizationMaximumSpeakerCountBinding: Binding<Int> {
        Binding(
            get: { selectedFileDiarizationSpeakerRange.maximum },
            set: { newValue in
                let count = Self.clampedDiarizationSpeakerCount(newValue)
                fileDiarizationMaximumSpeakerCount = count
                if fileDiarizationMinimumSpeakerCount > count {
                    fileDiarizationMinimumSpeakerCount = count
                }
            }
        )
    }

    private var selectedStreamingSpeed: CLSSmokeStreamingSpeed {
        CLSSmokeStreamingSpeed(rawValue: streamingSpeedStorageValue) ?? .balanced
    }

    private var streamingSpeedBinding: Binding<CLSSmokeStreamingSpeed> {
        Binding(
            get: { selectedStreamingSpeed },
            set: { streamingSpeedStorageValue = $0.rawValue }
        )
    }

    private var liveInputBinding: Binding<CLSSmokeLiveInput> {
        Binding(
            get: { selectedLiveInput },
            set: { newValue in
                let previous = selectedLiveInput
                guard !newValue.requiresSystemAudio || systemAudioInputIsAvailable else {
                    return
                }
                liveInputStorageValue = newValue.rawValue
                if isListening, newValue != previous {
                    switchLiveInputAndRestart(to: newValue)
                }
            }
        )
    }

    private var selectedVADAvailability: CLSSmokeVADAvailability {
        guard let selectedSelection else {
            return CLSSmokeVADAvailability(
                isAvailable: false,
                message: "Model VAD availability unavailable until a provider is selected.",
                diagnosticValue: "unavailable:no-selection"
            )
        }
        return vadAvailability(for: selectedSelection)
    }

    private var isForcedVADUnavailable: Bool {
        selectedVADMode == .enabled && !selectedVADAvailability.isAvailable
    }

    private var isSelectedLiveInputUnavailable: Bool {
        selectedLiveInput.requiresSystemAudio && !systemAudioInputIsAvailable
    }

    private var systemAudioInputIsAvailable: Bool {
#if os(macOS)
        if #available(macOS 15.0, *) {
            return true
        }
#endif
        return false
    }

    private var werReferenceSummaryText: String {
        guard werReferenceWordCount > 0 else { return "Reference: none" }
        if werReferenceWordCount > CLSSmokeWERCalculator.maximumComparedWords {
            return "Reference: \(CLSSmokeWERCalculator.maximumComparedWords)+ words"
        }
        return "Reference: \(werReferenceWordCount) words"
    }

    private var liveWorkspace: some View {
        VStack(spacing: 0) {
            liveControlStrip
            Divider()
            liveTranscriptDebugPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var fileWorkspace: some View {
        VStack(spacing: 0) {
            fileControlStrip
            Divider()
            fileTranscriptCanvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var werWorkspace: some View {
        ScrollView {
            werPanel
                .frame(maxWidth: 860, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(CLSSmokePlatformColor.textBackground)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var liveTranscriptEmptyStateMessage: String {
        let input = activeListeningInput ?? selectedLiveInput
        if isListening {
            return input.emptyTranscriptPlaceholder
        }
        if isStarting {
            return "Starting \(input.displayName)..."
        }
        if visibleTranscriptSnapshot.processedDuration != nil {
            return "No speech captured from \(input.displayName)."
        }
        return "Ready to transcribe \(input.displayName)."
    }

    private var liveTranscriptEmptyStateDetail: String? {
        let input = activeListeningInput ?? selectedLiveInput
        if isStarting {
            return nil
        }
        if isListening {
            switch input {
            case .microphone:
                return "Speak into your microphone, or switch to System Audio or Meeting above."
            case .systemAudio:
                return "Captures audio playing from apps and videos — your microphone is off. Switch to Meeting above to capture both sides."
            case .meeting:
                return "Captures both your microphone and desktop playback audio simultaneously."
            }
        }
        if visibleTranscriptSnapshot.processedDuration != nil {
            switch input {
            case .systemAudio:
                return "System Audio only captures desktop playback (apps and videos), not your microphone. Switch to Meeting or Microphone above, then press Start Listening."
            case .microphone:
                return "Check your microphone input or switch to System Audio / Meeting above, then press Start Listening."
            case .meeting:
                return "Check your microphone and desktop playback levels, then press Start Listening."
            }
        }
        switch input {
        case .systemAudio:
            return "Captures desktop playback audio (apps and videos). Press Start Listening to begin."
        case .microphone:
            return "Captures your microphone. Press Start Listening to begin."
        case .meeting:
            return "Captures both your microphone and desktop playback audio for calls and meetings. Press Start Listening to begin."
        }
    }

    private var liveTranscriptDebugPane: some View {
        LiveTranscriptDebugView(
            eventDescriptions: visibleEventDescriptions,
            snapshot: visibleTranscriptSnapshot,
            totalEventDescriptionCount: visibleEventDescriptionTotalCount,
            emptyStateMessage: liveTranscriptEmptyStateMessage,
            emptyStateDetail: liveTranscriptEmptyStateDetail,
            showsEventStream: $showLiveLog,
            showsEventStreamByDefault: false,
            showsHeaderLogToggle: true,
            speakerIdentityMap: $liveSpeakerIdentityMap,
            copyAllEventDescriptions: {
                copyEventDescriptions(liveDiagnostics.eventDescriptions)
            },
            copyTranscript: {
                copyTranscript(liveDiagnostics.transcriptSnapshot)
            },
            clearTranscript: (isListening || isStarting) ? nil : {
                resetTranscriptDiagnostics()
            }
        )
    }

    private var liveControlStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            CLSSmokeWrappingFlowLayout(spacing: 8, lineSpacing: 8) {
                if isListening {
                    Button {
                        stopListening()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)

                    Button {
                        if let selectedPipelineSelection {
                            startListening(
                                with: selectedPipelineSelection,
                                preserveTranscript: hasPendingModelChangeWhileListening
                            )
                        }
                    } label: {
                        if hasPendingModelChangeWhileListening, let targetName = selectedProviderDisplayName {
                            Label("Switch to \(targetName)", systemImage: "arrow.triangle.2.circlepath")
                        } else {
                            Label("Restart", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(selectedSelection == nil || isConfirmDisabled)
                } else if isStarting {
                    Button {} label: {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Starting...")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(true)

                    Button {
                        stopListening()
                    } label: {
                        Label("Cancel", systemImage: "xmark")
                    }
                } else {
                    Button {
                        if let selectedPipelineSelection {
                            startListening(with: selectedPipelineSelection)
                        }
                    } label: {
                        Label("Start Listening", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedSelection == nil || isConfirmDisabled)
                }

                if CLSSmokeLiveInput.allCases.count > 1 {
                    Picker("Input", selection: liveInputBinding) {
                        ForEach(CLSSmokeLiveInput.allCases) { input in
                            Text(input.displayName)
                                .tag(input)
                                .disabled(input.requiresSystemAudio && !systemAudioInputIsAvailable)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 280)
                    .disabled(isStarting || isFileTranscribing)
                }

                Button {
                    showLiveOptionsPopover.toggle()
                } label: {
                    Label("Options", systemImage: "slider.horizontal.3")
                }
                .popover(isPresented: $showLiveOptionsPopover, arrowEdge: .bottom) {
                    liveOptionsPopoverContent
                }

                if useLiveDiarization {
                    optionChip("Diarization", systemImage: "person.2")
                }
                if recordLiveAudio {
                    optionChip("Rec", systemImage: "record.circle")
                }
                if selectedStreamingSpeed != .balanced {
                    optionChip(selectedStreamingSpeed.displayName, systemImage: "gauge.medium")
                }
                if selectedVADMode != .disabled {
                    optionChip("VAD: \(selectedVADMode.displayName)", systemImage: "waveform.badge.magnifyingglass")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            CLSSmokeLiveAudioMonitorSection(
                store: audioInputMonitorStore,
                meetingMicStore: meetingMicrophoneMonitorStore,
                meetingSystemStore: meetingSystemAudioMonitorStore,
                input: activeListeningInput ?? selectedLiveInput,
                isActive: isListening || isStarting,
                isListening: isListening,
                hasTranscriptText: visibleTranscriptSnapshot.hasTranscriptText,
                systemAudioInputIsAvailable: systemAudioInputIsAvailable,
                onSwitchInput: { targetInput in
                    switchLiveInputAndRestart(to: targetInput)
                }
            )

            HStack(spacing: 10) {
                Label(statusMessage, systemImage: statusTone.systemImageName)
                    .font(.caption)
                    .foregroundStyle(statusTone.color)
                    .lineLimit(2)

                Spacer(minLength: 8)

                if let activeRecordingURL {
                    Label(activeRecordingURL.lastPathComponent, systemImage: "record.circle")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.red)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            if let liveLoadProgress {
                installProgressBar(liveLoadProgress)
            }

            if isSelectedLiveInputUnavailable {
                Text("\(selectedLiveInput.displayName) input requires macOS 15 or newer.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if isForcedVADUnavailable {
                Text(selectedVADAvailability.message)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(CLSSmokePlatformColor.windowBackground, ignoresSafeAreaEdges: [])
    }

    private func optionChip(_ title: String, systemImage: String) -> some View {
        Button {
            showLiveOptionsPopover = true
        } label: {
            Label(title, systemImage: systemImage)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.secondary.opacity(0.14))
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var liveOptionsPopoverContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Live Options")
                .font(.headline)

            if isListening || isStarting {
                Label("Stop listening to change session options.", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                Toggle("Use live diarization", isOn: $useLiveDiarization)
                    .modifier(CLSSmokePlatformCheckboxToggleStyle())
                    .disabled(isStarting || isListening || isFileTranscribing)

                HStack(spacing: 10) {
                    Toggle("Record live audio", isOn: $recordLiveAudio)
                        .modifier(CLSSmokePlatformCheckboxToggleStyle())
                        .disabled(isStarting || isListening || isFileTranscribing)

                    Spacer(minLength: 8)

                    Button {
                        openLiveRecordingsFolder()
                    } label: {
                        Label("Open Folder", systemImage: "folder")
                    }
                    .controlSize(.small)
                }

                if systemAudioInputIsAvailable {
                    VStack(alignment: .leading, spacing: 3) {
                        Toggle("Echo cancellation (Meeting)", isOn: $enableMeetingVoiceProcessing)
                            .modifier(CLSSmokePlatformCheckboxToggleStyle())
                            .disabled(isStarting || isListening || isFileTranscribing)
                        Text("Reduces speaker bleed into your mic when not wearing headphones. Turn off if Bluetooth headphones switch to call quality.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Divider()

            vadSettings

            if selectedLiveInput.requiresMicrophone {
                Divider()
                MicrophonePermissionStatusView(status: microphoneStatus)
            }
        }
        .padding(16)
        .frame(width: 380)
    }

    private var vadSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Speed")
                    .font(.caption.weight(.semibold))
                    .frame(width: 74, alignment: .leading)

                Picker("Speed", selection: streamingSpeedBinding) {
                    ForEach(CLSSmokeStreamingSpeed.allCases) { speed in
                        Text(speed.displayName).tag(speed)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .disabled(isStarting || isListening || isFileTranscribing)
            }

            HStack(spacing: 10) {
                Text("Model VAD")
                    .font(.caption.weight(.semibold))
                    .frame(width: 74, alignment: .leading)

                Picker("Model VAD", selection: vadModeBinding) {
                    ForEach(CLSSmokeVADMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .disabled(isStarting || isListening || isFileTranscribing)
            }

            HStack(spacing: 10) {
                Text("Sensitivity")
                    .font(.caption.weight(.semibold))
                    .frame(width: 74, alignment: .leading)

                Picker("Sensitivity", selection: vadSensitivityBinding) {
                    ForEach(CLSSmokeVADSensitivity.allCases) { sensitivity in
                        Text(sensitivity.displayName).tag(sensitivity)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .disabled(isStarting || isListening || isFileTranscribing || selectedVADMode == .disabled)
            }

            Text(selectedVADAvailability.message)
                .font(.caption)
                .foregroundStyle(isForcedVADUnavailable ? .orange : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var fileControlStrip: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                fileDropTarget

                VStack(alignment: .trailing, spacing: 8) {
                    if isFileTranscribing {
                        Button {
                            cancelFileTranscription()
                        } label: {
                            Label("Cancel", systemImage: "xmark.circle")
                                .frame(minWidth: 104)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    } else {
                        Button {
                            startFileTranscription()
                        } label: {
                            Label("Transcribe", systemImage: "text.quote")
                                .frame(minWidth: 104)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(selectedFileURL == nil || isStarting)
                    }

                    Button {
                        chooseAudioFile()
                    } label: {
                        Label("Pick File", systemImage: "folder")
                            .frame(minWidth: 104)
                    }
                    .disabled(isFileTranscribing || isStarting)
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            CLSSmokeWrappingFlowLayout(spacing: 12, lineSpacing: 8) {
                Toggle("Diarize speakers", isOn: $useFileDiarization)
                    .modifier(CLSSmokePlatformCheckboxToggleStyle())
                    .disabled(isFileTranscribing || isStarting)

                if useFileDiarization {
                    Picker("Speaker count", selection: fileDiarizationSpeakerCountModeBinding) {
                        ForEach(CLSSmokeDiarizationSpeakerCountMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                    .disabled(isFileTranscribing || isStarting)

                    fileDiarizationInlineSpeakerSteppers
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                if isFileTranscribing && fileLoadProgress == nil {
                    ProgressView()
                        .controlSize(.small)
                }
                Label(fileStatusMessage, systemImage: fileStatusTone.systemImageName)
                    .font(.caption)
                    .foregroundStyle(fileStatusTone.color)
                    .lineLimit(2)
            }

            if let fileLoadProgress {
                installProgressBar(fileLoadProgress)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(CLSSmokePlatformColor.windowBackground, ignoresSafeAreaEdges: [])
    }

    @ViewBuilder
    private var fileDiarizationInlineSpeakerSteppers: some View {
        switch selectedFileDiarizationSpeakerCountMode {
        case .automatic:
            EmptyView()
        case .exact:
            Stepper(
                value: fileDiarizationExactSpeakerCountBinding,
                in: Self.diarizationSpeakerCountBounds
            ) {
                Text("Exact \(selectedFileDiarizationExactSpeakerCount)")
                    .font(.caption.monospacedDigit())
            }
            .fixedSize(horizontal: true, vertical: false)
            .disabled(isFileTranscribing || isStarting)
        case .range:
            let range = selectedFileDiarizationSpeakerRange
            HStack(spacing: 10) {
                Stepper(
                    value: fileDiarizationMinimumSpeakerCountBinding,
                    in: Self.diarizationSpeakerCountBounds
                ) {
                    Text("Min \(range.minimum)")
                        .font(.caption.monospacedDigit())
                }
                .fixedSize(horizontal: true, vertical: false)

                Stepper(
                    value: fileDiarizationMaximumSpeakerCountBinding,
                    in: Self.diarizationSpeakerCountBounds
                ) {
                    Text("Max \(range.maximum)")
                        .font(.caption.monospacedDigit())
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .disabled(isFileTranscribing || isStarting)
        }
    }

    @ViewBuilder
    private var fileTranscriptCanvas: some View {
        if let fileTranscript {
            fileTranscriptResult(fileTranscript, analysisResult: fileAnalysisResult)
        } else if isFileTranscribing {
            VStack(spacing: 12) {
                if let fileLoadProgress {
                    Text("Preparing \(fileLoadProgress.displayName ?? "speech model")...")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                    ProgressView(value: fileLoadProgress.fractionCompleted)
                        .progressViewStyle(.linear)
                        .frame(maxWidth: 300)
                    Text(fileLoadProgress.shortStatusDescription)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                } else {
                    ProgressView()
                        .controlSize(.regular)
                    Text("Transcribing \(selectedFileURL?.lastPathComponent ?? "file")...")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(fileStatusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(CLSSmokePlatformColor.textBackground)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(selectedFileURL == nil ? "Pick or drop an audio or movie file to transcribe." : "Ready to transcribe \(selectedFileURL?.lastPathComponent ?? "file").")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(CLSSmokePlatformColor.textBackground)
        }
    }

    private var werPanel: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("WER Reference", systemImage: "chart.bar.doc.horizontal")
                        .font(.headline)

                    Spacer()

                    Text(werReferenceSummaryText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(werReferenceWordCount > 0 ? Color.secondary : Color.orange)

                    if !werReports.isEmpty || !modelBenchmarkRuns.isEmpty {
                        Button {
                            werHypotheses.removeAll(keepingCapacity: true)
                            werReports.removeAll(keepingCapacity: true)
                            modelBenchmarkRuns.removeAll(keepingCapacity: true)
                        } label: {
                            Label("Clear Runs", systemImage: "trash")
                        }
                        .controlSize(.small)
                    }
                }

                TextEditor(text: $werReferenceText)
                    .font(.system(.callout, design: .monospaced))
                    .frame(height: 140)
                    .padding(6)
                    .scrollContentBackground(.hidden)
                    .background(CLSSmokePlatformColor.controlBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                    }

                if let currentTranscriptWERReport {
                    Label("Current transcript: \(currentTranscriptWERReport.summaryText)", systemImage: "checkmark.seal")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                } else if werReferenceWordCount > 0 {
                    Text("Waiting for visible or completed transcript text.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Paste reference text to measure Word Error Rate across live and file runs.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if !werReports.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Latest by Mode")
                        .font(.subheadline.weight(.semibold))

                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(CLSSmokeWERApproach.allCases) { approach in
                            if let report = werReports[approach] {
                                HStack {
                                    Text(approach.displayName)
                                        .font(.callout.weight(.medium))
                                        .frame(width: 110, alignment: .leading)
                                    Text(report.summaryText)
                                        .font(.callout.monospaced())
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                            }
                        }
                    }
                    .padding(12)
                    .background(CLSSmokePlatformColor.controlBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }

            if !modelBenchmarkRuns.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Model Comparison")
                        .font(.subheadline.weight(.semibold))

                    VStack(spacing: 0) {
                        ForEach(Array(modelBenchmarkRuns.enumerated()), id: \.element.id) { index, run in
                            let runWER = werReferenceWordCount > 0
                                ? CLSSmokeWERCalculator.report(
                                    referenceText: werReferenceText,
                                    hypothesisText: run.hypothesisText
                                )
                                : nil

                            if index > 0 {
                                Divider()
                            }

                            HStack(alignment: .center, spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(run.key.modelDisplayName)
                                        .font(.callout.weight(.medium))
                                        .lineLimit(1)
                                    HStack(spacing: 8) {
                                        Text(run.key.approach.displayName)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        if run.wordTimestampCount > 0 {
                                            Text("\(run.wordTimestampCount) words")
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }

                                Spacer()

                                if let speed = run.speedSummaryText {
                                    Text(speed)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }

                                if let runWER {
                                    Text(runWER.summaryText)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.primary)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                        }
                    }
                    .background(CLSSmokePlatformColor.controlBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .padding(20)
    }

    private var fileDropTarget: some View {
        HStack(spacing: 12) {
            Image(systemName: selectedFileURL == nil ? "arrow.down.doc" : "waveform")
                .font(.title3)
                .foregroundStyle(isFileDropTargeted ? Color.accentColor : Color.secondary)

            VStack(alignment: .leading, spacing: 2) {
                Text(selectedFileURL?.lastPathComponent ?? "Drop an audio or movie file here")
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text("MP3, WAV, M4A, MP4, MOV, CAF, AIFF, FLAC")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
        .background(isFileDropTargeted ? Color.accentColor.opacity(0.12) : CLSSmokePlatformColor.controlBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(
                    isFileDropTargeted ? Color.accentColor : Color.secondary.opacity(0.35),
                    style: StrokeStyle(lineWidth: 1, dash: [6, 4])
                )
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !isFileTranscribing && !isStarting else { return }
            chooseAudioFile()
        }
        .onDrop(
            of: [UTType.fileURL.identifier],
            isTargeted: $isFileDropTargeted,
            perform: handleFileDrop
        )
    }

    private func fileTranscriptResult(
        _ transcript: Transcript,
        analysisResult: SpeechAnalysisResult?
    ) -> some View {
        let rawTurns = LiveTranscriptTurn.turns(from: transcript.segments)
        let rawSpeakers = LiveTranscriptTurn.detectedSpeakerIDs(in: rawTurns)
        let canonicalSpeakers = fileSpeakerIdentityMap.canonicalSpeakerIDs(from: rawSpeakers)
        let turns = LiveTranscriptTurn.applying(fileSpeakerIdentityMap, to: rawTurns)
        let diarization = analysisResult?.diarization.map { $0.applying(fileSpeakerIdentityMap) }
        let diagnostics = analysisResult?.diagnostics ?? []

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Label("Transcript", systemImage: "text.quote")
                    .font(.headline)
                    .fixedSize(horizontal: true, vertical: false)

                Text(fileMetricsSummary(transcript: transcript, diarization: diarization))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                if !canonicalSpeakers.isEmpty {
                    Button {
                        showFileSpeakerDirectory.toggle()
                    } label: {
                        Label("Speakers (\(canonicalSpeakers.count))", systemImage: "person.2")
                    }
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .popover(isPresented: $showFileSpeakerDirectory, arrowEdge: .bottom) {
                        SpeakerDirectoryPopoverView(
                            availableSpeakers: rawSpeakers,
                            identityMap: $fileSpeakerIdentityMap
                        )
                    }
                }

                if !transcript.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button {
                        let formatted = LiveTranscriptTurn.formattedTranscript(from: turns)
                        copyToPasteboard(formatted.isEmpty ? transcript.text : formatted)
                        recentlyCopiedFileTranscript = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_400_000_000)
                            recentlyCopiedFileTranscript = false
                        }
                    } label: {
                        Label(
                            recentlyCopiedFileTranscript ? "Copied" : "Copy",
                            systemImage: recentlyCopiedFileTranscript ? "checkmark" : "doc.on.doc"
                        )
                    }
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                }

                if analysisResult != nil {
                    Button {
                        prepareFileTranscriptionExport(
                            transcript: transcript,
                            analysisResult: analysisResult
                        )
                    } label: {
                        Label("Export ZIP", systemImage: "square.and.arrow.up")
                    }
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)

            Divider()

            if let activeSpeaker = editingFileSpeaker {
                let canonicalActive = fileSpeakerIdentityMap.canonicalID(for: activeSpeaker)
                if canonicalSpeakers.contains(canonicalActive) {
                    SpeakerRenameBarView(
                        speaker: canonicalActive,
                        availableSpeakers: canonicalSpeakers,
                        identityMap: $fileSpeakerIdentityMap,
                        onDismiss: {
                            editingFileSpeaker = nil
                        }
                    )
                    Divider()
                }
            }

            ScrollView {
                SpeakerTranscriptTurnsView(
                    turns: turns,
                    emptyStateMessage: "No transcript text returned.",
                    highlightedSpeaker: editingFileSpeaker.map { fileSpeakerIdentityMap.canonicalID(for: $0) },
                    onSelectSpeaker: { speaker in
                        let canonical = fileSpeakerIdentityMap.canonicalID(for: speaker)
                        if editingFileSpeaker.map({ fileSpeakerIdentityMap.canonicalID(for: $0) }) == canonical {
                            editingFileSpeaker = nil
                        } else {
                            editingFileSpeaker = canonical
                        }
                    }
                )
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !diagnostics.isEmpty {
                Divider()
                DisclosureGroup("Analysis Diagnostics (\(diagnostics.count))", isExpanded: $showFileDiagnostics) {
                    ScrollView {
                        Text(diagnostics.map(Self.describeDiagnostic).joined(separator: "\n"))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .foregroundStyle(.secondary)
                            .padding(.top, 6)
                    }
                    .frame(maxHeight: 120)
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(CLSSmokePlatformColor.windowBackground)
            }
        }
        .background(CLSSmokePlatformColor.textBackground)
    }

    private func fileMetricsSummary(
        transcript: Transcript,
        diarization: DiarizationResult?
    ) -> String {
        var parts: [String] = ["\(transcript.segments.count) segs"]
        if let diarization {
            parts.append("\(diarization.speakers.count) spk")
            parts.append("\(diarization.turns.count) turns")
        }
        if let duration = transcript.duration {
            parts.append(LiveTranscriptTurn.formatTimestamp(duration))
        }
        if let processingDuration = fileProcessingDuration {
            parts.append("in \(Self.formatDuration(processingDuration))")
            if let audioDuration = transcript.duration, audioDuration > 0 {
                parts.append(String(format: "%.2f×", processingDuration / audioDuration))
            }
        }
        return parts.joined(separator: " · ")
    }

    private func switchLiveInputAndRestart(to targetInput: CLSSmokeLiveInput) {
        liveInputStorageValue = targetInput.rawValue
        guard let selectedPipelineSelection else {
            stopListening()
            return
        }
        startListening(
            with: selectedPipelineSelection,
            liveInputOverride: targetInput,
            preserveTranscript: true
        )
    }

    private func startListening(
        with selection: SpeechPipelineSelection,
        liveInputOverride: CLSSmokeLiveInput? = nil,
        preserveTranscript: Bool = false
    ) {
        let storedSelectionValue = selection.storageValue
        selectionStorageValue = storedSelectionValue
        let sessionSelectionValue = selection
            .applyingDiarizationUsage(useLiveDiarization ? .streaming : [])
            .storageValue
        let vadMode = selectedVADMode
        let vadSensitivity = selectedVADSensitivity
        let streamingSpeed = selectedStreamingSpeed
        let vadAvailability = vadAvailability(for: selection.transcription)
        let liveInput = liveInputOverride ?? selectedLiveInput
        guard !liveInput.requiresSystemAudio || systemAudioInputIsAvailable else {
            statusTone = .error
            statusMessage = "\(liveInput.displayName) input requires macOS 15 or newer."
            return
        }
        guard vadMode != .enabled || vadAvailability.isAvailable else {
            statusTone = .error
            statusMessage = "Model VAD is not available for the selected provider."
            return
        }

        let stoppedSidebarInstall: Task<Void, Never>?
        if sidebarProviderInstall?.selection == selection.transcription {
            stoppedSidebarInstall = cancelSidebarFluidAudioInstall(refreshAfter: false)
        } else {
            stoppedSidebarInstall = nil
        }
        let stoppedFileTask = cancelFileTranscription(updateStatus: false)
        let stoppedLiveTask = stopListening(updateStatus: false, unloadProvider: false)

        let sessionID = UUID()
        activeSessionID = sessionID
        activeListeningInput = liveInput
        activeRecordingURL = nil
        if !preserveTranscript {
            loadedInfo = nil
        }
        resetAudioInputMonitors()
        if preserveTranscript {
            cancelDeferredTranscriptDisplayRefresh()
            liveDiagnostics.archiveCurrentTranscriptForInputSwitch()
            liveDiagnostics.hasReceivedSpeakerAttributedSnapshot = false
            liveDiagnostics.transcriptSnapshot.beginNewSessionPreservingTranscript()
            visibleTranscriptSnapshot = liveDiagnostics.transcriptSnapshot
            resetDiagnosticThrottleState()
            if liveDiagnostics.persistedSessionID == nil {
                liveDiagnostics.persistedSessionID = sessionID
                liveDiagnostics.persistedSessionCreatedAt = Date()
            }
            liveDiagnostics.persistedSourceKind = liveInput.sessionSourceKind
        } else {
            resetTranscriptDiagnostics()
            liveDiagnostics.persistedSessionID = sessionID
            liveDiagnostics.persistedSessionCreatedAt = Date()
            liveDiagnostics.persistedSourceKind = liveInput.sessionSourceKind
        }
        isStarting = true
        isListening = false
        statusTone = .secondary
        statusMessage = preserveTranscript
            ? "Switching to \(liveInput.displayName)..."
            : "Preparing selected provider..."

        transcriptionTask = Task {
            await stoppedSidebarInstall?.value
            await stoppedFileTask?.value
            await stoppedLiveTask?.value
            guard !Task.isCancelled else { return }
            await runLiveTranscriptionSession(
                id: sessionID,
                selectionStorageValue: sessionSelectionValue,
                liveInput: liveInput,
                vadMode: vadMode,
                vadSensitivity: vadSensitivity,
                streamingSpeed: streamingSpeed
            )
        }
    }

    @discardableResult
    private func stopListening(updateStatus: Bool = true, unloadProvider: Bool = false) -> Task<Void, Never>? {
        persistLiveSessionImmediately(status: .completed)
        liveAutosaveTask?.cancel()
        liveAutosaveTask = nil
        activeSessionID = nil
        let capture = captureSession
        captureSession = nil
        let task = transcriptionTask
        transcriptionTask = nil
        capture?.stop()
        task?.cancel()
        isStarting = false
        isListening = false
        liveLoadProgress = nil
        activeListeningInput = nil
        activeRecordingURL = nil
        resetAudioInputMonitors()

        if unloadProvider {
            loadedInfo = nil
            loadedStreamingDiarizerSelection = nil
            Task {
                await LocalSpeechEngine.shared.unload()
            }
        }

        if updateStatus {
            statusTone = .secondary
            statusMessage = "Stopped."
        }

        return task
    }

    private func runLiveTranscriptionSession(
        id: UUID,
        selectionStorageValue: String,
        liveInput: CLSSmokeLiveInput,
        vadMode: CLSSmokeVADMode,
        vadSensitivity: CLSSmokeVADSensitivity,
        streamingSpeed: CLSSmokeStreamingSpeed
    ) async {
        var recordingContext: CLSSmokeLiveRecordingContext?
        do {
            if liveInput.requiresMicrophone {
                guard await ensureMicrophoneAccess() else {
                    finishSession(id: id, message: "Microphone access is required to listen.", tone: .error)
                    return
                }
            }

            guard activeSessionID == id else { return }
            guard let plan = await LocalSpeechEngine.pipelineLoadPlan(
                from: selectionStorageValue,
                in: library,
                locale: .current,
                diarizationPlanner: diarizationModelManager
            ) else {
                finishSession(id: id, message: "Selected speech pipeline is no longer available.", tone: .error)
                return
            }
            librarySnapshot = await library.snapshot()

            guard whisperRuntimeIsAvailableIfNeeded(for: plan.transcription.selection) else {
                finishSession(id: id, message: WhisperRuntimeSmoke.linkStatus().displayDescription, tone: .error)
                return
            }

            let vadAvailability = vadAvailability(for: plan.transcription.selection)
            guard vadMode != .enabled || vadAvailability.isAvailable else {
                finishSession(id: id, message: "Model VAD is not available for the selected provider.", tone: .error)
                return
            }

            let alreadyLoadedSelection = await LocalSpeechEngine.shared.currentSelection()
            statusMessage = Self.modelLoadStatusMessage(
                for: plan.transcription,
                alreadyLoadedSelection: alreadyLoadedSelection
            )
            if alreadyLoadedSelection != plan.transcription.selection,
               case .fluidAudio = plan.transcription.selection {
                liveLoadProgress = SpeechProviderInstallProgress(
                    selection: plan.transcription.selection,
                    displayName: plan.transcription.displayName,
                    fractionCompleted: 0,
                    phase: .starting
                )
            }

            let loadThrottler = CLSSmokeInstallProgressThrottler()
            let loaded: LocalSpeechLoadedModelInfo
            do {
                loaded = try await LocalSpeechEngine.shared.load(
                    selection: plan.transcription.selection,
                    from: library,
                    options: SpeechLoadOptions(
                        locale: .current,
                        installSystemAssetsIfNeeded: true
                    ),
                    onProgress: { progress in
                        guard loadThrottler.shouldEmit(progress) else { return }
                        Task { @MainActor in
                            guard activeSessionID == id else { return }
                            liveLoadProgress = progress
                            statusMessage = Self.providerInstallStatusMessage(
                                displayName: progress.displayName ?? plan.transcription.displayName,
                                progress: progress
                            )
                        }
                    }
                )
            } catch {
                liveLoadProgress = nil
                if case .fluidAudio = plan.transcription.selection {
                    await refreshProviderOptions()
                }
                throw error
            }

            liveLoadProgress = nil
            if case .fluidAudio = plan.transcription.selection {
                await refreshProviderOptions()
            }

            guard activeSessionID == id else { return }
            loadedInfo = loaded
            liveDiagnostics.persistedTranscriptionModelName = loaded.displayName
            liveDiagnostics.persistedTranscriptionSelection = loaded.selection.storageValue
            liveDiagnostics.persistedDiarizationModelName = plan.streamingDiarization?.displayName
            liveDiagnostics.persistedDiarizationSelection = plan.selection.diarization.streaming?.storageValue
            appendEvent(.diagnostic(TranscriptionDiagnostic(
                source: "smoke.vad",
                message: "mode=\(vadMode.diagnosticValue) sensitivity=\(vadSensitivity.diagnosticValue) provider=\(loaded.backend.displayName) availability=\(vadAvailability.diagnosticValue)"
            )))
            appendEvent(.diagnostic(TranscriptionDiagnostic(
                source: "smoke.input",
                message: "input=\(liveInput.diagnosticValue)"
            )))

            if let streamingPlan = plan.streamingDiarization,
               let streamingSelection = plan.selection.diarization.streaming {
                let streamingDiarizerReady: Bool
                if loadedStreamingDiarizerSelection == streamingSelection,
                   let existing = await LocalSpeechEngine.shared.activeStreamingDiarizer() as? FluidAudioStreamingSpeakerDiarizer,
                   let backend = Self.streamingDiarizationBackend(for: streamingSelection) {
                    streamingDiarizerReady = await existing.isInstalled(backend: backend)
                } else {
                    streamingDiarizerReady = false
                }

                if !streamingDiarizerReady {
                    statusMessage = "Loading \(streamingPlan.displayName)..."
                    let diarizationThrottler = CLSSmokeInstallProgressThrottler()
                    let streamingDiarizer = try await diarizationModelManager.installStreamingDiarizer(
                        selection: streamingSelection,
                        onProgress: { progress in
                            let mapped = progress.providerInstallProgress(displayName: streamingPlan.displayName)
                            guard diarizationThrottler.shouldEmit(mapped) else { return }
                            Task { @MainActor in
                                guard activeSessionID == id else { return }
                                liveLoadProgress = mapped
                                statusMessage = "Installing \(streamingPlan.displayName): \(Self.formatDiarizationInstallProgress(progress))"
                            }
                        }
                    )
                    liveLoadProgress = nil
                    guard activeSessionID == id else { return }
                    await LocalSpeechEngine.shared.registerStreamingDiarizer(streamingDiarizer)
                    loadedStreamingDiarizerSelection = streamingSelection
                }
                appendEvent(.diagnostic(TranscriptionDiagnostic(
                    source: "smoke.diarization",
                    message: "live=\(streamingPlan.displayName) selection=\(streamingSelection.storageValue)"
                )))
            }

            let capture = try makeCaptureSession(for: liveInput)
            captureSession = capture
            isStarting = false
            isListening = true
            statusTone = .listening
            statusMessage = Self.liveStatusMessage(
                input: liveInput,
                transcriptionDisplayName: loaded.displayName,
                diarizationDisplayName: plan.streamingDiarization?.displayName
            )

            let audio = capture.start(configuration: AudioCaptureConfiguration(
                preferredSampleRate: 16_000,
                preferredChannelCount: 1,
                frameDuration: 0.1
            ))
            if recordLiveAudio {
                let targetSessionID = liveDiagnostics.persistedSessionID ?? id
                let context = try makeLiveRecordingContext(for: liveInput, sessionID: targetSessionID)
                recordingContext = context
                activeRecordingURL = context.fileURL
                liveDiagnostics.persistedAudioFilename = context.fileURL.lastPathComponent
                logLiveRecordingStarted(context)
            }
            let transcriptionAudio = recordingContext.map {
                AudioChunkStreams.recording(audio, recorder: $0.recorder)
            } ?? audio
            let analyzer = await LocalSpeechEngine.shared.makeAnalyzer()
            let stream = analyzer.stream(
                audio: transcriptionAudio,
                options: StreamingSpeechAnalysisOptions(
                    transcription: StreamingTranscriptionOptions(
                        transcription: TranscriptionOptions(
                            useCase: .dictation,
                            language: Locale.current.language.languageCode?.identifier,
                            timestampMode: loaded.capabilities.supportsWordTimestamps ? .words : .segments,
                            voiceActivityDetection: VoiceActivityDetectionOptions(
                                mode: vadMode.runtimeMode,
                                sensitivity: vadSensitivity.runtimeSensitivity
                            )
                        ),
                        strategy: streamingSpeed.runtimeStrategy
                    ),
                    diarization: streamingDiarizationRequest(for: plan.selection.diarization.streaming),
                    backlogPolicy: .dropDiarization
                )
            )

            for try await event in stream {
                try Task.checkCancellation()
                guard activeSessionID == id else { return }
                appendAnalysisEvent(event)
                if case .completed(let result) = event,
                   let transcript = result.speakerAttributedTranscript ?? result.transcript {
                    let wordTimestampCount = transcript.segments.reduce(0) { $0 + $1.words.count }
                    recordWER(
                        approach: liveWERApproach(for: vadMode),
                        modelDisplayName: loaded.displayName,
                        hypothesisText: transcript.text,
                        audioDuration: transcript.duration,
                        processingDuration: nil,
                        wordTimestampCount: wordTimestampCount
                    )
                }
            }

            await finishLiveRecording(recordingContext, sessionID: id)
            await persistLiveSessionNow(status: .completed)
            guard activeSessionID == id else { return }
            finishSession(id: id, message: "Listening completed.", tone: .secondary)
        } catch is CancellationError {
            await finishLiveRecording(recordingContext, sessionID: id)
            await persistLiveSessionNow(status: .completed)
            finishSession(id: id, message: "Stopped.", tone: .secondary)
        } catch {
            if let recordingContext {
                logLiveRecordingFailure(error, context: recordingContext)
            }
            await finishLiveRecording(recordingContext, sessionID: id)
            await persistLiveSessionNow(status: .failed)
            guard activeSessionID == id else { return }
            loadedStreamingDiarizerSelection = nil
            await LocalSpeechEngine.shared.unload()
            finishSession(id: id, message: error.localizedDescription, tone: .error)
        }
    }

    private func makeCaptureSession(for input: CLSSmokeLiveInput) throws -> any AudioCapturing {
        switch input {
        case .microphone:
            return AVAudioEngineCaptureSession()
        case .systemAudio:
#if os(macOS)
            guard #available(macOS 15.0, *) else {
                throw CLSSmokeLiveInputError.systemAudioRequiresMacOS15
            }
            return SystemAudioCaptureSession(options: SystemAudioCaptureOptions(
                excludesCurrentProcessAudio: true
            ))
#else
            throw CLSSmokeLiveInputError.systemAudioRequiresMacOS15
#endif
        case .meeting:
#if os(macOS)
            guard #available(macOS 15.0, *) else {
                throw CLSSmokeLiveInputError.systemAudioRequiresMacOS15
            }
            let micStore = meetingMicrophoneMonitorStore
            let systemStore = meetingSystemAudioMonitorStore
            return MeetingAudioCaptureSession(options: MeetingAudioCaptureOptions(
                enablesMicrophoneVoiceProcessing: enableMeetingVoiceProcessing,
                excludesCurrentProcessAudio: true,
                onLevels: { snapshot in
                    Task { @MainActor in
                        micStore.record(snapshot.microphone)
                        systemStore.record(snapshot.systemAudio)
                    }
                }
            ))
#else
            throw CLSSmokeLiveInputError.systemAudioRequiresMacOS15
#endif
        }
    }

    private func resetAudioInputMonitors() {
        audioInputMonitorStore.reset()
        meetingMicrophoneMonitorStore.reset()
        meetingSystemAudioMonitorStore.reset()
    }

    private func makeLiveRecordingContext(
        for input: CLSSmokeLiveInput,
        sessionID: UUID
    ) throws -> CLSSmokeLiveRecordingContext {
        liveDiagnostics.persistedAudioIndex += 1
        let filename = liveDiagnostics.persistedAudioIndex <= 1
            ? "audio.m4a"
            : "audio-\(liveDiagnostics.persistedAudioIndex).m4a"
        let fileURL = sessionStore.audioFileURL(for: sessionID, filename: filename)
        return CLSSmokeLiveRecordingContext(
            fileURL: fileURL,
            recorder: AudioChunkFileRecorder(configuration: AudioRecordingConfiguration(
                fileURL: fileURL,
                format: .m4aAAC(bitRate: 64_000),
                overwriteExistingFile: true,
                createParentDirectories: true
            ))
        )
    }

    private func openLiveRecordingsFolder() {
        let directory = sessionStore.rootDirectory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
#if os(macOS)
            guard NSWorkspace.shared.open(directory) else {
                statusMessage = "Could not open sessions folder."
                statusTone = .error
                return
            }
#else
            statusMessage = "Sessions and recordings are saved in the app container."
            statusTone = .secondary
#endif
        } catch {
            statusMessage = "Could not open sessions folder: \(error.localizedDescription)"
            statusTone = .error
        }
    }

    private func logLiveRecordingStarted(_ context: CLSSmokeLiveRecordingContext) {
        let message = "started file=\(context.fileURL.lastPathComponent) path=\(context.fileURL.path)"
        appendEvent(.diagnostic(TranscriptionDiagnostic(
            source: "smoke.recording",
            message: message
        )))
        CLSSmokeConsoleDiagnostics.log("recording \(message)")
    }

    private func logLiveRecordingFailure(_ error: Error, context: CLSSmokeLiveRecordingContext) {
        let message = "sessionError file=\(context.fileURL.lastPathComponent) error=\(error.localizedDescription)"
        appendEvent(.diagnostic(TranscriptionDiagnostic(
            source: "smoke.recording",
            message: message
        )))
        CLSSmokeConsoleDiagnostics.log("recording \(message) path=\(context.fileURL.path)")
    }

    private func finishLiveRecording(_ context: CLSSmokeLiveRecordingContext?, sessionID: UUID) async {
        guard let context else { return }
        defer {
            if activeRecordingURL == context.fileURL {
                activeRecordingURL = nil
            }
        }

        let shouldAppendDiagnostic = activeSessionID == nil || activeSessionID == sessionID
        do {
            if let summary = try await context.recorder.finish() {
                let message = "finished file=\(summary.fileURL.lastPathComponent) duration=\(Self.formatDuration(summary.duration)) frames=\(summary.frameCount) sampleRate=\(Int(summary.sampleRate)) channels=\(summary.channelCount)"
                if shouldAppendDiagnostic {
                    appendEvent(.diagnostic(TranscriptionDiagnostic(
                        source: "smoke.recording",
                        message: message
                    )))
                }
                CLSSmokeConsoleDiagnostics.log("recording \(message) path=\(summary.fileURL.path)")
            } else {
                let message = "empty file=\(context.fileURL.lastPathComponent)"
                if shouldAppendDiagnostic {
                    appendEvent(.diagnostic(TranscriptionDiagnostic(
                        source: "smoke.recording",
                        message: message
                    )))
                }
                CLSSmokeConsoleDiagnostics.log("recording \(message) path=\(context.fileURL.path)")
            }
        } catch {
            let message = "finishFailed file=\(context.fileURL.lastPathComponent) error=\(error.localizedDescription)"
            if shouldAppendDiagnostic {
                appendEvent(.diagnostic(TranscriptionDiagnostic(
                    source: "smoke.recording",
                    message: message
                )))
            }
            CLSSmokeConsoleDiagnostics.log("recording \(message) path=\(context.fileURL.path)")
        }
    }

    private func chooseAudioFile() {
#if os(macOS)
        let panel = NSOpenPanel()
        panel.title = "Choose Audio or Movie File"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = Self.supportedAudioFileTypes

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }
        selectFile(url, startImmediately: true)
#else
        showAudioFileImporter = true
#endif
    }

    private func handleFileImportResult(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            retainSelectedFileSecurityScope(url)
            selectFile(url, startImmediately: true)
        case .failure(let error):
            fileStatusTone = .error
            fileStatusMessage = error.localizedDescription
        }
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }) else {
            return false
        }

        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
            let url = Self.fileURL(from: item)
            Task { @MainActor in
                if let error {
                    fileStatusTone = .error
                    fileStatusMessage = error.localizedDescription
                    return
                }
                guard let url else {
                    fileStatusTone = .error
                    fileStatusMessage = "Could not read the dropped file URL."
                    return
                }
                selectFile(url, startImmediately: true)
            }
        }
        return true
    }

    private func selectFile(_ url: URL, startImmediately: Bool) {
        guard Self.isSupportedAudioFile(url) else {
            selectedFileURL = url
            fileTranscript = nil
            fileAnalysisResult = nil
            fileProcessingDuration = nil
            clearFileTranscriptionExport()
            fileStatusTone = .error
            fileStatusMessage = "Unsupported file extension: \(url.lastPathComponent)"
            return
        }

        selectedFileURL = url
        fileTranscript = nil
        fileAnalysisResult = nil
        fileProcessingDuration = nil
        activePersistedFileSessionID = nil
        fileSpeakerIdentityMap = SpeakerIdentityMap()
        editingFileSpeaker = nil
        clearFileTranscriptionExport()
        fileStatusTone = .secondary
        fileStatusMessage = "Selected \(url.lastPathComponent)."

        if startImmediately {
            startFileTranscription()
        }
    }

    private func retainSelectedFileSecurityScope(_ url: URL) {
        guard url.startAccessingSecurityScopedResource() else { return }
        releaseSelectedFileSecurityScope()
        scopedFileAccessURL = url
    }

    private func releaseSelectedFileSecurityScope() {
        scopedFileAccessURL?.stopAccessingSecurityScopedResource()
        scopedFileAccessURL = nil
    }

    private func startFileTranscription() {
        guard let selectedFileURL else {
            fileStatusTone = .error
            fileStatusMessage = "Choose an audio or movie file first."
            return
        }
        guard let selectedPipelineSelection else {
            fileStatusTone = .error
            fileStatusMessage = "Choose a speech pipeline first."
            return
        }

        let storedSelectionValue = selectedPipelineSelection.storageValue
        selectionStorageValue = storedSelectionValue
        let sessionSelectionValue = selectedPipelineSelection
            .applyingDiarizationUsage(useFileDiarization ? .file : [])
            .storageValue
        let vadMode = selectedVADMode
        let vadSensitivity = selectedVADSensitivity
        let diarizationOptions = selectedFileDiarizationOptions

        let wasLiveActive = isListening || isStarting
        let stoppedSidebarInstall: Task<Void, Never>?
        if sidebarProviderInstall?.selection == selectedPipelineSelection.transcription {
            stoppedSidebarInstall = cancelSidebarFluidAudioInstall(refreshAfter: false)
        } else {
            stoppedSidebarInstall = nil
        }
        let stoppedFileTask = cancelFileTranscription(updateStatus: false)
        let stoppedLiveTask = stopListening(updateStatus: false, unloadProvider: false)
        if wasLiveActive {
            statusTone = .secondary
            statusMessage = "Live listening stopped for file transcription."
        }

        let sessionID = UUID()
        activeFileTranscriptionID = sessionID
        fileTranscript = nil
        fileAnalysisResult = nil
        fileProcessingDuration = nil
        activePersistedFileSessionID = nil
        fileSpeakerIdentityMap = SpeakerIdentityMap()
        editingFileSpeaker = nil
        clearFileTranscriptionExport()
        isFileTranscribing = true
        fileStatusTone = .listening
        fileStatusMessage = "Preparing \(selectedFileURL.lastPathComponent)..."

        fileTranscriptionTask = Task {
            await stoppedSidebarInstall?.value
            await stoppedFileTask?.value
            await stoppedLiveTask?.value
            guard !Task.isCancelled else { return }
            await runFileTranscriptionSession(
                id: sessionID,
                fileURL: selectedFileURL,
                selectionStorageValue: sessionSelectionValue,
                vadMode: vadMode,
                vadSensitivity: vadSensitivity,
                diarizationOptions: diarizationOptions
            )
        }
    }

    private func whisperRuntimeIsAvailableIfNeeded(for selection: SpeechModelSelection) -> Bool {
        guard case .installed = selection else { return true }
        return WhisperRuntimeSmoke.linkStatus().isUsable
    }

    @discardableResult
    private func cancelFileTranscription(updateStatus: Bool = true) -> Task<Void, Never>? {
        activeFileTranscriptionID = nil
        let task = fileTranscriptionTask
        fileTranscriptionTask?.cancel()
        fileTranscriptionTask = nil
        isFileTranscribing = false
        fileLoadProgress = nil

        if updateStatus {
            fileStatusTone = .secondary
            fileStatusMessage = "File transcription cancelled."
        }

        return task
    }

    private func runFileTranscriptionSession(
        id: UUID,
        fileURL: URL,
        selectionStorageValue: String,
        vadMode: CLSSmokeVADMode,
        vadSensitivity: CLSSmokeVADSensitivity,
        diarizationOptions: DiarizationOptions
    ) async {
        do {
            guard activeFileTranscriptionID == id else { return }
            fileStatusMessage = "Loading selected provider..."

            guard let plan = await LocalSpeechEngine.pipelineLoadPlan(
                from: selectionStorageValue,
                in: library,
                locale: .current,
                diarizationPlanner: diarizationModelManager
            ) else {
                finishFileTranscription(
                    id: id,
                    message: "Selected speech pipeline is no longer available.",
                    tone: .error
                )
                return
            }
            librarySnapshot = await library.snapshot()

            guard whisperRuntimeIsAvailableIfNeeded(for: plan.transcription.selection) else {
                finishFileTranscription(
                    id: id,
                    message: WhisperRuntimeSmoke.linkStatus().displayDescription,
                    tone: .error
                )
                return
            }

            let vadAvailability = vadAvailability(for: plan.transcription.selection)
            guard vadMode != .enabled || vadAvailability.isAvailable else {
                finishFileTranscription(
                    id: id,
                    message: "Model VAD is not available for the selected provider.",
                    tone: .error
                )
                return
            }

            let alreadyLoadedSelection = await LocalSpeechEngine.shared.currentSelection()
            fileStatusMessage = Self.modelLoadStatusMessage(
                for: plan.transcription,
                alreadyLoadedSelection: alreadyLoadedSelection
            )
            if alreadyLoadedSelection != plan.transcription.selection,
               case .fluidAudio = plan.transcription.selection {
                fileLoadProgress = SpeechProviderInstallProgress(
                    selection: plan.transcription.selection,
                    displayName: plan.transcription.displayName,
                    fractionCompleted: 0,
                    phase: .starting
                )
            }

            let loadThrottler = CLSSmokeInstallProgressThrottler()
            let loaded: LocalSpeechLoadedModelInfo
            do {
                loaded = try await LocalSpeechEngine.shared.load(
                    selection: plan.transcription.selection,
                    from: library,
                    options: SpeechLoadOptions(
                        locale: .current,
                        installSystemAssetsIfNeeded: true
                    ),
                    onProgress: { progress in
                        guard loadThrottler.shouldEmit(progress) else { return }
                        Task { @MainActor in
                            guard activeFileTranscriptionID == id else { return }
                            fileLoadProgress = progress
                            fileStatusMessage = Self.providerInstallStatusMessage(
                                displayName: progress.displayName ?? plan.transcription.displayName,
                                progress: progress
                            )
                        }
                    }
                )
            } catch {
                fileLoadProgress = nil
                if case .fluidAudio = plan.transcription.selection {
                    await refreshProviderOptions()
                }
                throw error
            }

            fileLoadProgress = nil
            if case .fluidAudio = plan.transcription.selection {
                await refreshProviderOptions()
            }

            guard activeFileTranscriptionID == id else { return }
            loadedInfo = loaded
            appendEvent(.started(loaded.backend))
            let diarizationDiagnostic = plan.fileDiarization == nil
                ? "none"
                : Self.diarizationOptionsDiagnosticValue(diarizationOptions)
            appendEvent(.diagnostic(TranscriptionDiagnostic(
                source: "smoke.file",
                message: [
                    "file=\(fileURL.lastPathComponent)",
                    "provider=\(loaded.backend.displayName)",
                    "vad=\(vadMode.diagnosticValue)",
                    "sensitivity=\(vadSensitivity.diagnosticValue)",
                    "availability=\(vadAvailability.diagnosticValue)",
                    "diarization=\(diarizationDiagnostic)"
                ].joined(separator: " ")
            )))

            if let filePlan = plan.fileDiarization,
               let fileSelection = plan.selection.diarization.file {
                fileStatusMessage = "Installing \(filePlan.displayName)..."
                let diarizationThrottler = CLSSmokeInstallProgressThrottler()
                let diarizer = try await diarizationModelManager.installFileDiarizer(
                    selection: fileSelection,
                    onProgress: { progress in
                        let mapped = progress.providerInstallProgress(displayName: filePlan.displayName)
                        guard diarizationThrottler.shouldEmit(mapped) else { return }
                        Task { @MainActor in
                            guard activeFileTranscriptionID == id else { return }
                            fileLoadProgress = mapped
                            fileStatusMessage = "Installing \(filePlan.displayName): \(Self.formatDiarizationInstallProgress(progress))"
                        }
                    }
                )
                fileLoadProgress = nil
                await LocalSpeechEngine.shared.registerDiarizer(diarizer)
                appendEvent(.diagnostic(TranscriptionDiagnostic(
                    source: "smoke.diarization",
                    message: "file=\(filePlan.displayName) selection=\(fileSelection.storageValue) \(Self.diarizationOptionsDiagnosticValue(diarizationOptions))"
                )))
            }

            fileStatusMessage = Self.fileStatusMessage(
                fileURL: fileURL,
                transcriptionDisplayName: loaded.displayName,
                diarizationDisplayName: plan.fileDiarization?.displayName
            )
            let startedAt = Date()
            let analyzer = await LocalSpeechEngine.shared.makeAnalyzer()
            let result = try await analyzer.analyze(
                file: fileURL,
                options: SpeechAnalysisOptions(
                    transcription: TranscriptionOptions(
                        useCase: .general,
                        language: Locale.current.language.languageCode?.identifier,
                        timestampMode: loaded.capabilities.supportsWordTimestamps ? .words : .segments,
                        voiceActivityDetection: VoiceActivityDetectionOptions(
                            mode: vadMode.runtimeMode,
                            sensitivity: vadSensitivity.runtimeSensitivity
                        )
                    ),
                    diarization: fileDiarizationRequest(
                        for: plan.selection.diarization.file,
                        options: diarizationOptions
                    )
                )
            )
            let processingDuration = Date().timeIntervalSince(startedAt)
            let transcript = result.speakerAttributedTranscript ?? result.transcript ?? Transcript()

            guard activeFileTranscriptionID == id else { return }
            fileTranscript = transcript
            fileAnalysisResult = result
            fileProcessingDuration = processingDuration

            let audioDuration = Self.analysisAudioDuration(result: result, transcript: transcript)
            let wordTimestampCount = transcript.segments.reduce(0) { $0 + $1.words.count }
            recordWER(
                approach: .fileTranscription,
                modelDisplayName: loaded.displayName,
                hypothesisText: transcript.text,
                audioDuration: audioDuration > 0 ? audioDuration : nil,
                processingDuration: processingDuration,
                wordTimestampCount: wordTimestampCount
            )
            await persistCompletedFileSession(
                fileURL: fileURL,
                analysisResult: result,
                audioDuration: audioDuration,
                transcriptionDisplayName: loaded.displayName,
                transcriptionSelection: loaded.selection.storageValue,
                diarizationDisplayName: plan.fileDiarization?.displayName,
                diarizationSelection: plan.selection.diarization.file?.storageValue
            )

            finishFileTranscription(
                id: id,
                message: Self.finishedFileStatusMessage(
                    fileURL: fileURL,
                    transcriptionDisplayName: loaded.displayName,
                    diarizationDisplayName: plan.fileDiarization?.displayName
                ),
                tone: .secondary
            )
        } catch is CancellationError {
            finishFileTranscription(id: id, message: "File transcription cancelled.", tone: .secondary)
        } catch {
            guard activeFileTranscriptionID == id else { return }
            finishFileTranscription(id: id, message: error.localizedDescription, tone: .error)
        }
    }

    private func finishFileTranscription(id: UUID, message: String, tone: CLSSmokeStatusTone) {
        guard activeFileTranscriptionID == id else { return }

        fileTranscriptionTask = nil
        activeFileTranscriptionID = nil
        isFileTranscribing = false
        fileLoadProgress = nil
        fileStatusMessage = message
        fileStatusTone = tone
    }

    private func installProgressBar(_ progress: SpeechProviderInstallProgress) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: progress.fractionCompleted)
                .progressViewStyle(.linear)
            HStack(spacing: 8) {
                Text(progress.shortStatusDescription)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Text("\(progress.percentCompleted)%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func refreshProviderOptions() async {
        systemOptions = await LocalSpeechEngine.providerModelOptions(locale: .current)
    }

    private func startSidebarFluidAudioInstall(for option: SpeechSystemModelOption) {
        guard case .fluidAudio(let modelID) = option.selection else { return }
        guard effectiveSidebarProviderInstall == nil else { return }

        let initial = SpeechProviderInstallProgress(
            selection: option.selection,
            displayName: option.displayName,
            fractionCompleted: 0,
            phase: .starting
        )
        sidebarProviderInstall = initial
        let throttler = CLSSmokeInstallProgressThrottler()

        sidebarProviderInstallTask = Task {
            do {
                try await LocalSpeechEngine.shared.installFluidAudioModel(
                    modelID,
                    onProgress: { progress in
                        guard throttler.shouldEmit(progress) else { return }
                        Task { @MainActor in
                            guard sidebarProviderInstall?.selection == option.selection else { return }
                            sidebarProviderInstall = progress
                        }
                    }
                )
                sidebarProviderInstall = nil
                sidebarProviderInstallTask = nil
                await refreshProviderOptions()
                if !isListening && !isStarting {
                    statusTone = .secondary
                    statusMessage = "Downloaded \(option.displayName)."
                }
            } catch is CancellationError {
                sidebarProviderInstall = nil
                sidebarProviderInstallTask = nil
                await refreshProviderOptions()
                if !isListening && !isStarting {
                    statusTone = .secondary
                    statusMessage = "Paused download for \(option.displayName). Partial files kept for resume."
                }
            } catch {
                sidebarProviderInstall = nil
                sidebarProviderInstallTask = nil
                await refreshProviderOptions()
                if !isListening && !isStarting {
                    statusTone = .error
                    statusMessage = "Failed to download \(option.displayName): \(error.localizedDescription)"
                }
            }
        }
    }

    private func cancelProviderInstall(for option: SpeechSystemModelOption) {
        if sidebarProviderInstall?.selection == option.selection {
            cancelSidebarFluidAudioInstall(refreshAfter: true)
            return
        }
        if liveLoadProgress?.selection == option.selection {
            stopListening()
            Task { await refreshProviderOptions() }
            return
        }
        if fileLoadProgress?.selection == option.selection {
            cancelFileTranscription()
            Task { await refreshProviderOptions() }
        }
    }

    @discardableResult
    private func cancelSidebarFluidAudioInstall(refreshAfter: Bool) -> Task<Void, Never>? {
        let task = sidebarProviderInstallTask
        sidebarProviderInstallTask?.cancel()
        sidebarProviderInstallTask = nil
        sidebarProviderInstall = nil
        if refreshAfter {
            Task {
                await task?.value
                await refreshProviderOptions()
            }
        }
        return task
    }

    private func deleteFluidAudioProviderModel(_ option: SpeechSystemModelOption) async throws {
        guard case .fluidAudio(let modelID) = option.selection else { return }
        if loadedInfo?.selection == option.selection {
            if isListening || isStarting {
                stopListening(updateStatus: true, unloadProvider: true)
            } else {
                loadedInfo = nil
            }
        }
        try await LocalSpeechEngine.shared.deleteFluidAudioModel(modelID)
        await refreshProviderOptions()
    }

    private func prepareFileTranscriptionExport(
        transcript: Transcript,
        analysisResult: SpeechAnalysisResult?
    ) {
        guard let analysisResult else {
            fileStatusTone = .error
            fileStatusMessage = "No completed analysis result is available to export."
            return
        }

        do {
            let sourceFileName = selectedFileURL?.lastPathComponent
            fileTranscriptionExportDocument = try CLSSmokeTranscriptionExportBuilder.makeDocument(
                sourceFileName: sourceFileName,
                transcript: transcript,
                analysisResult: analysisResult,
                processingDuration: fileProcessingDuration,
                speakerIdentityMap: fileSpeakerIdentityMap
            )
            fileTranscriptionExportDefaultFilename = CLSSmokeTranscriptionExportBuilder.defaultArchiveFileName(
                sourceFileName: sourceFileName
            )
            showFileTranscriptionExporter = true
        } catch {
            fileStatusTone = .error
            fileStatusMessage = error.localizedDescription
        }
    }

    private func prepareSessionExport(_ session: SpeechSession) {
        do {
            let sourceName = session.metadata.sourceDescription ?? session.metadata.title
            fileTranscriptionExportDocument = try CLSSmokeTranscriptionExportBuilder.makeDocument(
                sourceFileName: sourceName,
                transcript: session.rawDisplayTranscript,
                analysisResult: session.payload.analysisResult,
                processingDuration: nil,
                speakerIdentityMap: session.payload.speakerIdentityMap
            )
            fileTranscriptionExportDefaultFilename = CLSSmokeTranscriptionExportBuilder.defaultArchiveFileName(
                sourceFileName: sourceName
            )
            showFileTranscriptionExporter = true
        } catch {
            statusTone = .error
            statusMessage = error.localizedDescription
        }
    }

    private func initializeSessionHistory() async {
        _ = try? await sessionStore.markInterruptedRecordings()
        if let sessions = try? await sessionStore.listSessions() {
            savedSessionCount = sessions.count
            historyRefreshToken += 1
        }
    }

    private func scheduleLiveSessionAutosave() {
        liveDiagnostics.autosaveDirty = true
        guard liveAutosaveTask == nil else { return }
        liveAutosaveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: liveAutosaveDebounceNanoseconds)
            liveAutosaveTask = nil
            guard liveDiagnostics.autosaveDirty else { return }
            await persistLiveSessionNow(status: isListening ? .recording : .completed)
        }
    }

    private func persistLiveSessionImmediately(status: SpeechSessionStatus) {
        guard let session = buildLiveSessionForPersistence(status: status) else {
            return
        }
        liveDiagnostics.autosaveDirty = false
        liveDiagnostics.hasPersistedSession = true
        let store = sessionStore
        Task {
            if (try? await store.saveSession(session)) != nil {
                let list = try? await store.listSessions()
                await MainActor.run {
                    if let list {
                        savedSessionCount = list.count
                    }
                    historyRefreshToken += 1
                }
            }
        }
    }

    private func persistLiveSessionNow(status: SpeechSessionStatus) async {
        guard let session = buildLiveSessionForPersistence(status: status) else {
            return
        }
        liveDiagnostics.autosaveDirty = false
        liveDiagnostics.hasPersistedSession = true
        if (try? await sessionStore.saveSession(session)) != nil {
            if let list = try? await sessionStore.listSessions() {
                savedSessionCount = list.count
            }
            historyRefreshToken += 1
        }
    }

    private func buildLiveSessionForPersistence(status: SpeechSessionStatus) -> SpeechSession? {
        guard let sessionID = liveDiagnostics.persistedSessionID,
              let analysisResult = liveDiagnostics.makeAnalysisResultForPersistence() else {
            return nil
        }

        let createdAt = liveDiagnostics.persistedSessionCreatedAt ?? Date()
        let sourceKind = liveDiagnostics.persistedSourceKind
        let metadata = SpeechSessionMetadata(
            id: sessionID,
            title: SpeechSessionMetadata.defaultTitle(
                sourceKind: sourceKind,
                sourceDescription: sourceKind.displayName,
                createdAt: createdAt
            ),
            isTitleCustomized: false,
            sourceKind: sourceKind,
            sourceDescription: sourceKind.displayName,
            createdAt: createdAt,
            updatedAt: Date(),
            duration: liveDiagnostics.transcriptSnapshot.processedDuration ?? 0,
            status: status,
            transcriptionModelName: liveDiagnostics.persistedTranscriptionModelName,
            transcriptionSelectionStorageValue: liveDiagnostics.persistedTranscriptionSelection,
            diarizationModelName: liveDiagnostics.persistedDiarizationModelName,
            diarizationSelectionStorageValue: liveDiagnostics.persistedDiarizationSelection,
            audioFilename: liveDiagnostics.persistedAudioFilename
        )
        let payload = SpeechSessionPayload(
            analysisResult: analysisResult,
            speakerIdentityMap: liveSpeakerIdentityMap
        )
        return SpeechSession(metadata: metadata, payload: payload)
    }

    private func persistCompletedFileSession(
        fileURL: URL,
        analysisResult: SpeechAnalysisResult,
        audioDuration: TimeInterval,
        transcriptionDisplayName: String,
        transcriptionSelection: String,
        diarizationDisplayName: String?,
        diarizationSelection: String?
    ) async {
        let now = Date()
        let sessionID = UUID()
        let metadata = SpeechSessionMetadata(
            id: sessionID,
            title: SpeechSessionMetadata.defaultTitle(
                sourceKind: .file,
                sourceDescription: fileURL.lastPathComponent,
                createdAt: now
            ),
            isTitleCustomized: false,
            sourceKind: .file,
            sourceDescription: fileURL.lastPathComponent,
            createdAt: now,
            updatedAt: now,
            duration: audioDuration,
            status: .completed,
            transcriptionModelName: transcriptionDisplayName,
            transcriptionSelectionStorageValue: transcriptionSelection,
            diarizationModelName: diarizationDisplayName,
            diarizationSelectionStorageValue: diarizationSelection
        )
        let session = SpeechSession(
            metadata: metadata,
            payload: SpeechSessionPayload(
                analysisResult: analysisResult,
                speakerIdentityMap: fileSpeakerIdentityMap
            )
        )
        if (try? await sessionStore.saveSession(session)) != nil {
            activePersistedFileSessionID = sessionID
            if let list = try? await sessionStore.listSessions() {
                savedSessionCount = list.count
            }
            historyRefreshToken += 1
        }
    }

    private func handleFileTranscriptionExportResult(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            fileStatusTone = .secondary
            fileStatusMessage = "Exported \(url.lastPathComponent)."
        case .failure(let error):
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError {
                return
            }
            fileStatusTone = .error
            fileStatusMessage = error.localizedDescription
        }
    }

    private func clearFileTranscriptionExport() {
        fileTranscriptionExportDocument = nil
        showFileTranscriptionExporter = false
        fileTranscriptionExportDefaultFilename = "transcription-export.zip"
    }

    private func ensureMicrophoneAccess() async -> Bool {
        microphoneStatus = MicrophonePermissionHelper.authorizationStatus()

        switch microphoneStatus {
        case .authorized:
            return true
        case .notDetermined:
            _ = await MicrophonePermissionHelper.requestAccess()
            microphoneStatus = MicrophonePermissionHelper.authorizationStatus()
            return microphoneStatus == .authorized
        case .denied, .restricted, .unknown:
            return false
        }
    }

    private func vadAvailability(for selection: SpeechModelSelection) -> CLSSmokeVADAvailability {
        switch selection {
        case .installed(let id):
            guard let model = librarySnapshot.model(id: id) else {
                return CLSSmokeVADAvailability(
                    isAvailable: false,
                    message: "Whisper model VAD unavailable: selected model is not installed.",
                    diagnosticValue: "unavailable:missing-installed-model"
                )
            }
            guard model.vadWeightsURL(in: library.root) != nil else {
                return CLSSmokeVADAvailability(
                    isAvailable: false,
                    message: "Whisper model VAD unavailable: selected model has no VAD asset.",
                    diagnosticValue: "unavailable:no-vad-asset"
                )
            }
            return CLSSmokeVADAvailability(
                isAvailable: true,
                message: "Whisper model VAD available.",
                diagnosticValue: "available:whisper-vad-asset"
            )
        case .system(.appleSpeech):
            guard let option = systemOptions.first(where: { $0.selection == .system(.appleSpeech) }) else {
                return CLSSmokeVADAvailability(
                    isAvailable: false,
                    message: "Apple Speech VAD availability is not available for the current locale.",
                    diagnosticValue: "unavailable:no-apple-option"
                )
            }
            guard option.availability.isAvailable else {
                return CLSSmokeVADAvailability(
                    isAvailable: false,
                    message: "Apple Speech VAD unavailable: \(option.availability.displayMessage)",
                    diagnosticValue: "unavailable:apple-\(option.availability.unavailableReason?.rawValue ?? "unknown")"
                )
            }
            return CLSSmokeVADAvailability(
                isAvailable: true,
                message: "Apple SpeechDetector available.",
                diagnosticValue: "available:apple-speechdetector"
            )
        case .fluidAudio(let id):
            return CLSSmokeVADAvailability(
                isAvailable: true,
                message: "FluidAudio \(FluidAudioASRModelCatalog.descriptor(for: id).displayName) uses built-in energy/EOU voice activity detection.",
                diagnosticValue: "available:fluid-audio-\(id.rawValue)"
            )
        }
    }

    private func fileDiarizationRequest(
        for selection: DiarizationModelSelection?,
        options: DiarizationOptions
    ) -> DiarizationRequest? {
        guard selection != nil else { return nil }
        return DiarizationRequest(options: options)
    }

    private func streamingDiarizationRequest(
        for selection: DiarizationModelSelection?
    ) -> StreamingDiarizationRequest? {
        guard let selection,
              let backend = Self.streamingDiarizationBackend(for: selection)
        else {
            return nil
        }
        return StreamingDiarizationRequest(backend: backend)
    }

    private static func streamingDiarizationBackend(
        for selection: DiarizationModelSelection
    ) -> StreamingDiarizationBackend? {
        switch selection.fluidAudioID {
        case .streamingSortformer:
            return .sortformer
        case .streamingLSEEND:
            return .lsEEND
        case .offline, nil:
            return nil
        }
    }

    private static func providerInstallStatusMessage(
        displayName: String,
        progress: SpeechProviderInstallProgress
    ) -> String {
        switch progress.phase {
        case .starting:
            return "Preparing \(displayName)..."
        case .listing:
            return "Checking files for \(displayName)..."
        case .downloading(let completedFiles, let totalFiles):
            if totalFiles > 0 {
                return "Downloading \(displayName) (\(completedFiles)/\(totalFiles) files, \(progress.percentCompleted)%)..."
            }
            return "Downloading \(displayName) (\(progress.percentCompleted)%)..."
        case .compiling(let modelName):
            let cleaned = modelName
                .replacingOccurrences(of: ".mlmodelc", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty {
                return "Compiling \(displayName) on ANE (\(progress.percentCompleted)%)..."
            }
            return "Compiling \(cleaned) for \(displayName) (\(progress.percentCompleted)%)..."
        case .loading:
            return "Loading \(displayName)..."
        case .finished:
            return "\(displayName) ready."
        }
    }

    private static func modelLoadStatusMessage(
        for plan: LocalSpeechLoadPlan,
        alreadyLoadedSelection: SpeechModelSelection?
    ) -> String {
        if alreadyLoadedSelection == plan.selection {
            return "Using loaded \(plan.displayName)..."
        }
        switch plan.selection {
        case .installed:
            return "Loading \(plan.displayName) from disk..."
        case .system:
            return "Loading \(plan.displayName)..."
        case .fluidAudio:
            if plan.availability == .available {
                return "Loading \(plan.displayName) from disk (first launch of a new build compiles on ANE)..."
            }
            return "Downloading and compiling \(plan.displayName) on ANE..."
        }
    }

    private static func liveStatusMessage(
        input: CLSSmokeLiveInput,
        transcriptionDisplayName: String,
        diarizationDisplayName: String?
    ) -> String {
        guard let diarizationDisplayName else {
            return "Listening to \(input.statusDisplayName) with \(transcriptionDisplayName)."
        }
        return "Listening to \(input.statusDisplayName) with \(transcriptionDisplayName) and \(diarizationDisplayName)."
    }

    private static func fileStatusMessage(
        fileURL: URL,
        transcriptionDisplayName: String,
        diarizationDisplayName: String?
    ) -> String {
        guard let diarizationDisplayName else {
            return "Transcribing \(fileURL.lastPathComponent) with \(transcriptionDisplayName)..."
        }
        return "Analyzing \(fileURL.lastPathComponent) with \(transcriptionDisplayName) and \(diarizationDisplayName)..."
    }

    private static func finishedFileStatusMessage(
        fileURL: URL,
        transcriptionDisplayName: String,
        diarizationDisplayName: String?
    ) -> String {
        guard let diarizationDisplayName else {
            return "Transcribed \(fileURL.lastPathComponent) with \(transcriptionDisplayName)."
        }
        return "Analyzed \(fileURL.lastPathComponent) with \(transcriptionDisplayName) and \(diarizationDisplayName)."
    }

    private static func analysisAudioDuration(
        result: SpeechAnalysisResult,
        transcript: Transcript
    ) -> TimeInterval {
        result.diarization?.duration
            ?? transcript.duration
            ?? transcript.segments.last?.endTime
            ?? 0
    }

    private static func clampedDiarizationSpeakerCount(_ count: Int) -> Int {
        min(diarizationSpeakerCountBounds.upperBound, max(diarizationSpeakerCountBounds.lowerBound, count))
    }

    private static func diarizationOptionsDiagnosticValue(_ options: DiarizationOptions) -> String {
        if let exactSpeakerCount = options.exactSpeakerCount {
            return "speakers=exact:\(exactSpeakerCount)"
        }

        if options.minimumSpeakerCount != nil || options.maximumSpeakerCount != nil {
            let minimum = options.minimumSpeakerCount.map(String.init) ?? "any"
            let maximum = options.maximumSpeakerCount.map(String.init) ?? "any"
            return "speakers=range:\(minimum)-\(maximum)"
        }

        return "speakers=automatic"
    }

    private static func formatDiarizationInstallProgress(_ progress: FluidAudioModelInstallProgress) -> String {
        let percentage = Int((progress.fractionCompleted * 100).rounded())
        switch progress.phase {
        case .starting(let backend):
            return "\(percentage)% starting\(backend.map { " \($0.rawValue)" } ?? "")"
        case .listing:
            return "\(percentage)% listing model files"
        case .downloading(let completedFiles, let totalFiles):
            return "\(percentage)% downloading \(completedFiles)/\(totalFiles)"
        case .compiling(let modelName):
            return "\(percentage)% compiling \(modelName)"
        case .finished:
            return "ready"
        }
    }

    private static func describeDiagnostic(_ diagnostic: SpeechDiagnostic) -> String {
        let time = diagnostic.time.map { " \(formatDuration($0))" } ?? ""
        return "\(diagnostic.source)\(time): \(diagnostic.message)"
    }

    private func appendAnalysisEvent(_ event: StreamingSpeechAnalysisEvent) {
        switch event {
        case .transcription(let transcriptEvent):
            switch transcriptEvent {
            case .snapshot(let snapshot):
                liveDiagnostics.latestRawTranscript = snapshot.transcript
                scheduleLiveSessionAutosave()
            case .completed(let transcript):
                liveDiagnostics.latestRawTranscript = transcript
                scheduleLiveSessionAutosave()
            default:
                break
            }
            if liveDiagnostics.hasReceivedSpeakerAttributedSnapshot {
                switch transcriptEvent {
                case .snapshot, .completed:
                    // Ignore raw unattributed ASR snapshots once live speaker attribution is active
                    // so the transcript never flashes between unattributed and speaker-grouped turns.
                    return
                case .diagnostic(let diagnostic) where diagnostic.code == .diarizationDropped:
                    liveDiagnostics.hasReceivedSpeakerAttributedSnapshot = false
                    appendEvent(transcriptEvent)
                default:
                    appendEvent(transcriptEvent)
                }
            } else {
                appendEvent(transcriptEvent)
            }
        case .diarization(let snapshot):
            liveDiagnostics.latestDiarization = snapshot.diarization
            liveDiagnostics.latestDiarizationStatus = .completed
            let description = Self.diarizationSnapshotDescription(snapshot)
            if description != lastDiarizationDiagnosticMessage {
                lastDiarizationDiagnosticMessage = description
                appendEvent(.diagnostic(TranscriptionDiagnostic(
                    source: "smoke.diarization",
                    message: description
                )))
            }
        case .speakerAttributedSnapshot(let snapshot):
            liveDiagnostics.hasReceivedSpeakerAttributedSnapshot = true
            liveDiagnostics.latestAttributedTranscript = snapshot.transcript
            liveDiagnostics.latestDiarizationStatus = .completed
            scheduleLiveSessionAutosave()
            appendEvent(.snapshot(snapshot))
        case .completed(let result):
            liveDiagnostics.completedAnalysisResult = result
            if let raw = result.transcript {
                liveDiagnostics.latestRawTranscript = raw
            }
            if let attributed = result.speakerAttributedTranscript {
                liveDiagnostics.latestAttributedTranscript = attributed
            }
            if let diarization = result.diarization {
                liveDiagnostics.latestDiarization = diarization
            }
            liveDiagnostics.latestDiarizationStatus = result.diarizationStatus
            persistLiveSessionImmediately(status: .completed)
            appendEvent(.diagnostic(TranscriptionDiagnostic(
                source: "smoke.analysis",
                message: Self.analysisCompletionDescription(result)
            )))
            if let speakerAttributedTranscript = result.speakerAttributedTranscript {
                appendEvent(.completed(speakerAttributedTranscript))
            } else if let rawTranscript = result.transcript {
                appendEvent(.completed(rawTranscript))
            }
        }
    }

    private static func diarizationSnapshotDescription(_ snapshot: StreamingDiarizationSnapshot) -> String {
        let stableTurns = snapshot.stable.turns.count
        let stableSpeakers = snapshot.stable.speakers.count
        let volatileTurns = snapshot.volatile?.turns.count ?? 0
        let volatileSpeakers = snapshot.volatile?.speakers.count ?? 0
        return "stableTurns=\(stableTurns) stableSpeakers=\(stableSpeakers) volatileTurns=\(volatileTurns) volatileSpeakers=\(volatileSpeakers)"
    }

    private static func analysisCompletionDescription(_ result: SpeechAnalysisResult) -> String {
        let transcriptSegments = result.transcript?.segments.count ?? 0
        let attributedSegments = result.speakerAttributedTranscript?.segments.count ?? 0
        let diarizationTurns = result.diarization?.turns.count ?? 0
        let speakers = result.diarization?.speakers.count ?? 0
        return "diarizationStatus=\(result.diarizationStatus.rawValue) transcriptSegments=\(transcriptSegments) attributedSegments=\(attributedSegments) turns=\(diarizationTurns) speakers=\(speakers)"
    }

    private func appendEvent(_ event: TranscriptEvent) {
        if case .audioLevel(let level) = event {
            audioInputMonitorStore.record(level)
        }

        let didLogEvent = shouldLogEvent(event)
        let hadVisibleTranscriptText = visibleTranscriptSnapshot.hasTranscriptText
        var trimmedEventOverflow = 0
        if didLogEvent {
            liveDiagnostics.eventDescriptions.append(LiveTranscriptDebugView.describe(event))
            trimmedEventOverflow = trimEventDescriptions()
        }

        let didApplyToTranscriptPanel = shouldApplyToTranscriptPanel(event)
        if didApplyToTranscriptPanel {
            liveDiagnostics.transcriptSnapshot.apply(event)
        }

        logLiveDiagnosticsIfNeeded(
            event: event,
            didLogEvent: didLogEvent,
            didApplyToTranscriptPanel: didApplyToTranscriptPanel,
            trimmedEventOverflow: trimmedEventOverflow
        )

        if didLogEvent {
            refreshVisibleEventDescriptionsIfNeeded(force: visibleEventDescriptions.isEmpty)
        }
        if didApplyToTranscriptPanel {
            refreshVisibleTranscriptSnapshotIfNeeded(
                force: shouldForceTranscriptDisplayUpdate(
                    for: event,
                    hadVisibleTranscriptText: hadVisibleTranscriptText
                )
            )
        }
    }

    private func recordWER(
        approach: CLSSmokeWERApproach,
        modelDisplayName: String,
        hypothesisText: String,
        audioDuration: TimeInterval?,
        processingDuration: TimeInterval?,
        wordTimestampCount: Int
    ) {
        werHypotheses[approach] = hypothesisText
        let key = CLSSmokeModelBenchmarkRun.Key(modelDisplayName: modelDisplayName, approach: approach)
        let entry = CLSSmokeModelBenchmarkRun(
            key: key,
            hypothesisText: hypothesisText,
            audioDuration: audioDuration,
            processingDuration: processingDuration,
            wordTimestampCount: wordTimestampCount,
            recordedAt: Date()
        )
        if let existingIndex = modelBenchmarkRuns.firstIndex(where: { $0.key == key }) {
            modelBenchmarkRuns[existingIndex] = entry
        } else {
            modelBenchmarkRuns.append(entry)
        }
        refreshWERReports()
    }

    private func liveWERApproach(for vadMode: CLSSmokeVADMode) -> CLSSmokeWERApproach {
        switch vadMode {
        case .enabled:
            return .liveVADEnabled
        case .disabled:
            return .liveVADDisabled
        case .automatic:
            return .liveVADAutomatic
        }
    }

    private func refreshWERReports() {
        guard werReferenceWordCount > 0 else {
            werReports.removeAll(keepingCapacity: true)
            return
        }

        var reports: [CLSSmokeWERApproach: CLSSmokeWERReport] = [:]
        for (approach, hypothesisText) in werHypotheses {
            if let report = CLSSmokeWERCalculator.report(
                referenceText: werReferenceText,
                hypothesisText: hypothesisText
            ) {
                reports[approach] = report
            }
        }
        werReports = reports
    }

    private func refreshWERState() {
        werReferenceWordCount = CLSSmokeWERCalculator.referenceWordCount(in: werReferenceText)
        refreshCurrentTranscriptWERReport(force: true)
        refreshWERReports()
    }

    private func refreshCurrentTranscriptWERReport(force: Bool = false) {
        guard werReferenceWordCount > 0 else {
            currentTranscriptWERReport = nil
            lastCurrentTranscriptWERUpdateDate = .distantPast
            return
        }

        let now = Date()
        guard force || now.timeIntervalSince(lastCurrentTranscriptWERUpdateDate) >= currentTranscriptWERUpdateInterval else {
            return
        }

        currentTranscriptWERReport = CLSSmokeWERCalculator.report(
            referenceText: werReferenceText,
            hypothesisText: visibleTranscriptSnapshot.transcriptText
        )
        lastCurrentTranscriptWERUpdateDate = now
    }

    @discardableResult
    private func trimEventDescriptions() -> Int {
        let overflow = liveDiagnostics.eventDescriptions.count - maximumRetainedEvents
        guard overflow > 0 else { return 0 }

        let removalCount = min(liveDiagnostics.eventDescriptions.count, overflow + retainedEventTrimBatchSize)
        liveDiagnostics.eventDescriptions.removeFirst(removalCount)
        return removalCount
    }

    private func refreshVisibleEventDescriptionsIfNeeded(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(liveDiagnostics.lastEventDisplayUpdateDate) >= eventDisplayUpdateInterval else {
            return
        }

        visibleEventDescriptions = Array(liveDiagnostics.eventDescriptions.suffix(visibleEventLineLimit))
        visibleEventDescriptionTotalCount = liveDiagnostics.eventDescriptions.count
        liveDiagnostics.lastEventDisplayUpdateDate = now
    }

    private func copyEventDescriptions(_ descriptions: [String]) {
        copyToPasteboard(descriptions.joined(separator: "\n"))
    }

    private func copyTranscript(_ snapshot: LiveTranscriptDebugSnapshot) {
        copyToPasteboard(snapshot.formattedTranscriptText(applying: liveSpeakerIdentityMap))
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

    private func refreshVisibleTranscriptSnapshotIfNeeded(force: Bool = false) {
        let now = Date()
        let elapsed = now.timeIntervalSince(liveDiagnostics.lastTranscriptDisplayUpdateDate)
        guard force || elapsed >= transcriptDisplayUpdateInterval else {
            scheduleDeferredTranscriptDisplayRefresh(after: transcriptDisplayUpdateInterval - elapsed)
            return
        }

        cancelDeferredTranscriptDisplayRefresh()
        visibleTranscriptSnapshot = liveDiagnostics.transcriptSnapshot
        liveDiagnostics.lastTranscriptDisplayUpdateDate = now
        refreshCurrentTranscriptWERReport(force: force)
    }

    private func scheduleDeferredTranscriptDisplayRefresh(after delay: TimeInterval) {
        guard transcriptDisplayRefreshTask == nil else { return }

        let nanoseconds = UInt64(max(0, delay) * 1_000_000_000)
        transcriptDisplayRefreshTask = Task { @MainActor in
            if nanoseconds > 0 {
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
            guard !Task.isCancelled else { return }

            transcriptDisplayRefreshTask = nil
            refreshVisibleTranscriptSnapshotIfNeeded(force: true)
        }
    }

    private func cancelDeferredTranscriptDisplayRefresh() {
        transcriptDisplayRefreshTask?.cancel()
        transcriptDisplayRefreshTask = nil
    }

    private func shouldForceTranscriptDisplayUpdate(
        for event: TranscriptEvent,
        hadVisibleTranscriptText: Bool
    ) -> Bool {
        if !hadVisibleTranscriptText, liveDiagnostics.transcriptSnapshot.hasTranscriptText {
            return true
        }

        switch event {
        case .completed, .stats:
            return true
        case .started, .audioLevel, .voiceActivity, .diagnostic, .snapshot, .progress:
            return false
        }
    }

    private func logLiveDiagnosticsIfNeeded(
        event: TranscriptEvent,
        didLogEvent: Bool,
        didApplyToTranscriptPanel: Bool,
        trimmedEventOverflow: Int
    ) {
        liveDiagnostics.eventCount += 1

        let now = Date()
        let segmentCountChanged = liveDiagnostics.transcriptSnapshot.segmentCount != liveDiagnostics.lastSegmentCount
        let reachedEventCap = liveDiagnostics.eventDescriptions.count >= maximumRetainedEvents
        let nearEventCap = liveDiagnostics.eventDescriptions.count >= maximumRetainedEvents - retainedEventTrimBatchSize
        let elapsed = now.timeIntervalSince(liveDiagnostics.lastSummaryLogDate)

        var reasons: [String] = []
        if liveDiagnostics.eventCount == 1 {
            reasons.append("first")
        }
        if segmentCountChanged {
            reasons.append("segment-change")
        }
        if reachedEventCap && !liveDiagnostics.hasLoggedEventCap {
            reasons.append("event-cap")
        }
        if nearEventCap && elapsed >= diagnosticLogThrottleInterval {
            reasons.append("near-cap")
        }

        guard !reasons.isEmpty else { return }

        let metrics = eventLogMetrics()
        CLSSmokeConsoleDiagnostics.log(
            "sourceEvent reason=\(reasons.joined(separator: ",")) " +
            "eventIndex=\(liveDiagnostics.eventCount) kind=\(Self.eventKind(event)) " +
            "logged=\(didLogEvent) applied=\(didApplyToTranscriptPanel) trimmed=\(trimmedEventOverflow) " +
            "eventLines=\(metrics.lineCount) eventTextUTF16=\(metrics.totalUTF16) " +
            "maxEventLineUTF16=\(metrics.maxLineUTF16) segments=\(liveDiagnostics.transcriptSnapshot.segmentCount) " +
            "stableUTF16=\(liveDiagnostics.transcriptSnapshot.stableText.utf16.count) " +
            "volatileUTF16=\(liveDiagnostics.transcriptSnapshot.volatileText.utf16.count)" +
            Self.eventMetricsSuffix(for: event)
        )

        liveDiagnostics.lastSummaryLogDate = now
        liveDiagnostics.lastSegmentCount = liveDiagnostics.transcriptSnapshot.segmentCount
        if reachedEventCap {
            liveDiagnostics.hasLoggedEventCap = true
        }
    }

    private func eventLogMetrics() -> (lineCount: Int, totalUTF16: Int, maxLineUTF16: Int) {
        var totalUTF16 = 0
        var maxLineUTF16 = 0

        for description in liveDiagnostics.eventDescriptions {
            let lineLength = description.utf16.count
            totalUTF16 += lineLength
            maxLineUTF16 = max(maxLineUTF16, lineLength)
        }

        if liveDiagnostics.eventDescriptions.count > 1 {
            totalUTF16 += liveDiagnostics.eventDescriptions.count - 1
        }

        return (liveDiagnostics.eventDescriptions.count, totalUTF16, maxLineUTF16)
    }

    private static func eventKind(_ event: TranscriptEvent) -> String {
        switch event {
        case .started:
            return "started"
        case .audioLevel:
            return "audioLevel"
        case .voiceActivity:
            return "voiceActivity"
        case .diagnostic:
            return "diagnostic"
        case .snapshot:
            return "snapshot"
        case .progress:
            return "progress"
        case .stats:
            return "stats"
        case .completed:
            return "completed"
        }
    }

    private static func eventMetricsSuffix(for event: TranscriptEvent) -> String {
        switch event {
        case .snapshot(let snapshot):
            return " sourceStableSegments=\(snapshot.stable.segments.count) sourceVolatileSegments=\(snapshot.volatile?.segments.count ?? 0) sourceVolatileUTF16=\(snapshot.volatile?.text.utf16.count ?? 0)"
        case .stats(let stats):
            return " statsSegments=\(stats.segmentCount) statsRTF=\(stats.realTimeFactor.map { String(format: "%.2f", $0) } ?? "n/a")"
        case .completed(let transcript):
            return " completedSegments=\(transcript.segments.count) completedTextUTF16=\(transcript.text.utf16.count)"
        case .diagnostic(let diagnostic):
            return " diagnosticSource=\(diagnostic.source) diagnosticMessageUTF16=\(diagnostic.message.utf16.count)"
        case .progress(let progress):
            return " processedDuration=\(formatDuration(progress.processedDuration))"
        case .audioLevel(let level):
            return " audioTime=\(formatDuration(level.time))"
        case .voiceActivity(let activity):
            return " vadState=\(activity.state.rawValue) vadEnd=\(formatDuration(activity.endTime))"
        case .started(let backend):
            return " backend=\(backend.displayName)"
        }
    }

    private func shouldLogEvent(_ event: TranscriptEvent) -> Bool {
        switch event {
        case .audioLevel(let level):
            return shouldLogAudioLevel(at: level.time)
        case .voiceActivity(let activity):
            return shouldLogVoiceActivity(activity)
        case .progress(let progress):
            return shouldLogProgress(processedDuration: progress.processedDuration)
        case .started, .diagnostic, .snapshot, .stats, .completed:
            return true
        }
    }

    private func shouldApplyToTranscriptPanel(_ event: TranscriptEvent) -> Bool {
        switch event {
        case .progress(let progress):
            return shouldUpdateTranscriptProgress(processedDuration: progress.processedDuration)
        case .snapshot, .stats, .completed:
            return true
        case .started, .audioLevel, .voiceActivity, .diagnostic:
            return false
        }
    }

    private func shouldLogAudioLevel(at time: TimeInterval) -> Bool {
        guard let lastTime = lastLoggedAudioLevelTime else {
            lastLoggedAudioLevelTime = time
            return true
        }

        guard time - lastTime >= diagnosticLogThrottleInterval else {
            return false
        }

        lastLoggedAudioLevelTime = time
        return true
    }

    private func shouldLogVoiceActivity(_ activity: VoiceActivityEvent) -> Bool {
        let stateChanged = lastLoggedVoiceActivityState != activity.state
        let elapsed = lastLoggedVoiceActivityTime.map { activity.endTime - $0 } ?? diagnosticLogThrottleInterval
        guard stateChanged || elapsed >= diagnosticLogThrottleInterval else {
            return false
        }

        lastLoggedVoiceActivityState = activity.state
        lastLoggedVoiceActivityTime = activity.endTime
        return true
    }

    private func shouldLogProgress(processedDuration: TimeInterval) -> Bool {
        guard let lastDuration = lastLoggedProgressDuration else {
            lastLoggedProgressDuration = processedDuration
            return true
        }

        guard processedDuration - lastDuration >= diagnosticLogThrottleInterval else {
            return false
        }

        lastLoggedProgressDuration = processedDuration
        return true
    }

    private func shouldUpdateTranscriptProgress(processedDuration: TimeInterval) -> Bool {
        guard let lastDuration = lastTranscriptProgressDuration else {
            lastTranscriptProgressDuration = processedDuration
            return true
        }

        guard processedDuration - lastDuration >= transcriptMetricThrottleInterval else {
            return false
        }

        lastTranscriptProgressDuration = processedDuration
        return true
    }

    private func resetDiagnosticThrottleState() {
        lastLoggedAudioLevelTime = nil
        lastLoggedVoiceActivityTime = nil
        lastLoggedVoiceActivityState = nil
        lastLoggedProgressDuration = nil
        lastTranscriptProgressDuration = nil
        lastDiarizationDiagnosticMessage = nil
    }

    private func resetTranscriptDiagnostics() {
        cancelDeferredTranscriptDisplayRefresh()
        visibleEventDescriptions.removeAll(keepingCapacity: true)
        visibleEventDescriptionTotalCount = 0
        visibleTranscriptSnapshot = LiveTranscriptDebugSnapshot()
        currentTranscriptWERReport = nil
        lastCurrentTranscriptWERUpdateDate = .distantPast
        liveSpeakerIdentityMap = SpeakerIdentityMap()
        liveDiagnostics.reset()
        resetDiagnosticThrottleState()
    }

    private func finishSession(id: UUID, message: String, tone: CLSSmokeStatusTone) {
        guard activeSessionID == id else { return }

        captureSession?.stop()
        captureSession = nil
        transcriptionTask = nil
        activeSessionID = nil
        activeListeningInput = nil
        resetAudioInputMonitors()
        isStarting = false
        isListening = false
        liveLoadProgress = nil
        statusMessage = message
        statusTone = tone
    }

    private static func isSupportedAudioFile(_ url: URL) -> Bool {
        let pathExtension = url.pathExtension.lowercased()
        guard !pathExtension.isEmpty else {
            return false
        }
        return supportedAudioFileExtensions.contains(pathExtension)
    }

    nonisolated private static func fileURL(from item: NSSecureCoding?) -> URL? {
        if let url = item as? URL {
            return url
        }

        if let data = item as? Data,
           let string = String(data: data, encoding: .utf8) {
            return fileURL(fromString: string)
        }

        if let string = item as? String {
            return fileURL(fromString: string)
        }

        return nil
    }

    nonisolated private static func fileURL(fromString string: String) -> URL? {
        if let url = URL(string: string), url.isFileURL {
            return url
        }

        return URL(fileURLWithPath: string)
    }

    private static func formatDuration(_ duration: TimeInterval) -> String {
        guard duration.isFinite else {
            return "n/a"
        }

        if duration < 60 {
            return String(format: "%.2fs", duration)
        }

        let minutes = Int(duration / 60)
        let seconds = duration - Double(minutes * 60)
        return String(format: "%d:%04.1f", minutes, seconds)
    }
}

private struct CLSSmokeVADAvailability: Hashable {
    var isAvailable: Bool
    var message: String
    var diagnosticValue: String
}

private struct CLSSmokeLiveRecordingContext {
    var fileURL: URL
    var recorder: AudioChunkFileRecorder
}

private struct CLSSmokeLiveAudioMonitorSection: View {
    let store: AudioInputMonitorStore
    let meetingMicStore: AudioInputMonitorStore
    let meetingSystemStore: AudioInputMonitorStore
    let input: CLSSmokeLiveInput
    let isActive: Bool
    let isListening: Bool
    let hasTranscriptText: Bool
    let systemAudioInputIsAvailable: Bool
    let onSwitchInput: (CLSSmokeLiveInput) -> Void

    private var silenceWarningThresholdSeconds: Int {
        switch input {
        case .meeting:
            return hasTranscriptText ? 15 : 8
        case .microphone, .systemAudio:
            return hasTranscriptText ? 12 : 3
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if input == .meeting {
                AudioInputLevelMeterView(
                    sourceLabel: "Microphone",
                    systemImageName: CLSSmokeLiveInput.microphone.systemImageName,
                    displayLevel: meetingMicStore.displayLevel,
                    isSustainedSilence: meetingMicStore.isSustainedSilence && store.isSustainedSilence,
                    hasReceivedLevel: meetingMicStore.hasReceivedLevel,
                    isClipping: meetingMicStore.isClipping,
                    isActive: isActive
                )
                AudioInputLevelMeterView(
                    sourceLabel: "System Audio",
                    systemImageName: CLSSmokeLiveInput.systemAudio.systemImageName,
                    displayLevel: meetingSystemStore.displayLevel,
                    isSustainedSilence: meetingSystemStore.isSustainedSilence && store.isSustainedSilence,
                    hasReceivedLevel: meetingSystemStore.hasReceivedLevel,
                    isClipping: meetingSystemStore.isClipping,
                    isActive: isActive
                )
            } else {
                AudioInputLevelMeterView(
                    sourceLabel: input.displayName,
                    systemImageName: input.systemImageName,
                    displayLevel: store.displayLevel,
                    isSustainedSilence: store.isSustainedSilence,
                    hasReceivedLevel: store.hasReceivedLevel,
                    isClipping: store.isClipping,
                    isActive: isActive
                )
            }

            if isListening && store.isSustainedSilence && store.silentSeconds >= silenceWarningThresholdSeconds {
                let silentSeconds = max(1, store.silentSeconds)
                switch input {
                case .systemAudio:
                    AudioInputSilenceWarningBanner(
                        title: "System Audio is silent",
                        message: "No desktop playback audio detected for \(silentSeconds)s. Speaking into your microphone?",
                        actionTitle: "Switch to Meeting",
                        actionSystemImageName: CLSSmokeLiveInput.meeting.systemImageName,
                        action: {
                            onSwitchInput(.meeting)
                        }
                    )
                case .microphone:
                    AudioInputSilenceWarningBanner(
                        title: "Microphone is silent",
                        message: "No microphone audio detected for \(silentSeconds)s. Check your mute switch or input device.",
                        actionTitle: systemAudioInputIsAvailable ? "Switch to System Audio" : nil,
                        actionSystemImageName: systemAudioInputIsAvailable ? CLSSmokeLiveInput.systemAudio.systemImageName : nil,
                        action: systemAudioInputIsAvailable ? {
                            onSwitchInput(.systemAudio)
                        } : nil
                    )
                case .meeting:
                    AudioInputSilenceWarningBanner(
                        title: "Meeting audio is silent",
                        message: "Neither Microphone nor System Audio detected for \(silentSeconds)s. Check your mute switch and desktop audio."
                    )
                }
            }
        }
    }
}

private struct CLSSmokeWrappingFlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache _: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var rows: [(width: CGFloat, height: CGFloat)] = []
        var currentRowWidth: CGFloat = 0
        var currentRowHeight: CGFloat = 0

        for subview in subviews {
            let itemProposal = ProposedViewSize(
                width: maxWidth.isFinite ? maxWidth : nil,
                height: nil
            )
            let size = subview.sizeThatFits(itemProposal)
            if currentRowWidth > 0, currentRowWidth + spacing + size.width > maxWidth {
                rows.append((currentRowWidth, currentRowHeight))
                currentRowWidth = size.width
                currentRowHeight = size.height
            } else {
                currentRowWidth = currentRowWidth > 0 ? currentRowWidth + spacing + size.width : size.width
                currentRowHeight = max(currentRowHeight, size.height)
            }
        }
        if currentRowWidth > 0 || currentRowHeight > 0 {
            rows.append((currentRowWidth, currentRowHeight))
        }

        let totalHeight = rows.reduce(CGFloat(0)) { $0 + $1.height }
            + CGFloat(max(0, rows.count - 1)) * lineSpacing
        let resolvedWidth = maxWidth.isFinite
            ? maxWidth
            : (rows.map(\.width).max() ?? 0)
        return CGSize(width: resolvedWidth, height: totalHeight)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal _: ProposedViewSize,
        subviews: Subviews,
        cache _: inout ()
    ) {
        let maxWidth = bounds.width
        var rows: [[(subview: LayoutSubview, size: CGSize)]] = []
        var currentRow: [(subview: LayoutSubview, size: CGSize)] = []
        var currentRowWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if !currentRow.isEmpty, currentRowWidth + spacing + size.width > maxWidth {
                rows.append(currentRow)
                currentRow = [(subview, size)]
                currentRowWidth = size.width
            } else {
                currentRowWidth = currentRow.isEmpty ? size.width : currentRowWidth + spacing + size.width
                currentRow.append((subview, size))
            }
        }
        if !currentRow.isEmpty {
            rows.append(currentRow)
        }

        var y = bounds.minY
        for row in rows {
            let rowHeight = row.map(\.size.height).max() ?? 0
            var x = bounds.minX
            for item in row {
                let itemY = y + (rowHeight - item.size.height) * 0.5
                item.subview.place(
                    at: CGPoint(x: x, y: itemY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + spacing
            }
            y += rowHeight + lineSpacing
        }
    }
}

private enum CLSSmokeWorkspaceTab: String, CaseIterable, Identifiable {
    case live
    case file
    case history
    case benchmark
    case models

    static var desktopTabs: [CLSSmokeWorkspaceTab] {
        [.live, .file, .history, .benchmark]
    }

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .live:
            return "Live"
        case .file:
            return "File"
        case .history:
            return "History"
        case .benchmark:
            return "WER"
        case .models:
            return "Models"
        }
    }

    var systemImageName: String {
        switch self {
        case .live:
            return "waveform.and.mic"
        case .file:
            return "doc.text.magnifyingglass"
        case .history:
            return "clock.arrow.circlepath"
        case .benchmark:
            return "chart.bar.doc.horizontal"
        case .models:
            return "shippingbox"
        }
    }
}

private enum CLSSmokeStreamingSpeed: String, CaseIterable, Identifiable {
    case fast
    case balanced
    case accurate

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fast:
            return "Fast"
        case .balanced:
            return "Balanced"
        case .accurate:
            return "Accurate"
        }
    }

    var runtimeStrategy: StreamingTranscriptionStrategy {
        switch self {
        case .fast:
            return .lowestLatency
        case .balanced:
            return .balanced
        case .accurate:
            return .accurate
        }
    }
}

private enum CLSSmokeLiveInput: String, CaseIterable, Identifiable {
    case microphone
    case systemAudio
    case meeting

    static var allCases: [CLSSmokeLiveInput] {
#if os(macOS)
        return [.microphone, .systemAudio, .meeting]
#else
        return [.microphone]
#endif
    }

    var id: String { rawValue }

    var requiresSystemAudio: Bool {
        self == .systemAudio || self == .meeting
    }

    var requiresMicrophone: Bool {
        self == .microphone || self == .meeting
    }

    var sessionSourceKind: SpeechSessionSourceKind {
        switch self {
        case .microphone:
            return .liveMicrophone
        case .systemAudio:
            return .liveSystemAudio
        case .meeting:
            return .liveMeeting
        }
    }

    var displayName: String {
        switch self {
        case .microphone:
            return "Microphone"
        case .systemAudio:
            return "System Audio"
        case .meeting:
            return "Meeting"
        }
    }

    var systemImageName: String {
        switch self {
        case .microphone:
            return "mic.fill"
        case .systemAudio:
            return "speaker.wave.2.fill"
        case .meeting:
            return "person.2.wave.2.fill"
        }
    }

    var emptyTranscriptPlaceholder: String {
        switch self {
        case .microphone:
            return "Listening to Microphone..."
        case .systemAudio:
            return "Listening to System Audio (desktop playback)..."
        case .meeting:
            return "Listening to Meeting (Microphone + System Audio)..."
        }
    }

    var statusDisplayName: String {
        switch self {
        case .microphone:
            return "the microphone"
        case .systemAudio:
            return "system audio"
        case .meeting:
            return "microphone + system audio"
        }
    }

    var diagnosticValue: String {
        rawValue
    }

    var recordingFilenameComponent: String {
        switch self {
        case .microphone:
            return "microphone"
        case .systemAudio:
            return "system-audio"
        case .meeting:
            return "meeting"
        }
    }
}

private enum CLSSmokeLiveInputError: Error, LocalizedError {
    case systemAudioRequiresMacOS15

    var errorDescription: String? {
        switch self {
        case .systemAudioRequiresMacOS15:
            return "System audio input requires macOS 15 or newer."
        }
    }
}

private enum CLSSmokeDiarizationSpeakerCountMode: String, CaseIterable, Identifiable {
    case automatic
    case exact
    case range

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic:
            return "Auto"
        case .exact:
            return "Exact"
        case .range:
            return "Range"
        }
    }
}

private enum CLSSmokeVADMode: String, CaseIterable, Identifiable {
    case disabled
    case enabled
    case automatic

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .disabled:
            return "Disabled"
        case .enabled:
            return "Enabled"
        case .automatic:
            return "Automatic"
        }
    }

    var runtimeMode: VoiceActivityDetectionMode {
        switch self {
        case .disabled:
            return .disabled
        case .enabled:
            return .enabled
        case .automatic:
            return .automatic
        }
    }

    var diagnosticValue: String {
        rawValue
    }
}

private enum CLSSmokeVADSensitivity: String, CaseIterable, Identifiable {
    case low
    case medium
    case high

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .low:
            return "Low"
        case .medium:
            return "Medium"
        case .high:
            return "High"
        }
    }

    var runtimeSensitivity: VoiceActivityDetectionSensitivity {
        switch self {
        case .low:
            return .low
        case .medium:
            return .medium
        case .high:
            return .high
        }
    }

    var diagnosticValue: String {
        rawValue
    }
}

private enum CLSSmokeStatusTone {
    case secondary
    case listening
    case error

    var systemImageName: String {
        switch self {
        case .secondary:
            return "info.circle"
        case .listening:
            return "waveform.and.mic"
        case .error:
            return "exclamationmark.triangle"
        }
    }

    var color: Color {
        switch self {
        case .secondary:
            return .secondary
        case .listening:
            return .green
        case .error:
            return .red
        }
    }
}
