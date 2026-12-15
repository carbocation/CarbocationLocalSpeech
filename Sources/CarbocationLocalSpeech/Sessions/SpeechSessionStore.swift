import Foundation

public enum SpeechSessionSourceKind: String, Codable, Hashable, Sendable, CaseIterable {
    case liveMicrophone
    case liveSystemAudio
    case liveMeeting
    case file
    case other

    public var displayName: String {
        switch self {
        case .liveMicrophone:
            return "Microphone"
        case .liveSystemAudio:
            return "System Audio"
        case .liveMeeting:
            return "Meeting"
        case .file:
            return "File"
        case .other:
            return "Session"
        }
    }

    public var systemImageName: String {
        switch self {
        case .liveMicrophone:
            return "mic.fill"
        case .liveSystemAudio:
            return "speaker.wave.2.fill"
        case .liveMeeting:
            return "person.2.wave.2.fill"
        case .file:
            return "doc.text.fill"
        case .other:
            return "waveform"
        }
    }
}

public enum SpeechSessionStatus: String, Codable, Hashable, Sendable, CaseIterable {
    case recording
    case completed
    case interrupted
    case failed

    public var displayName: String {
        switch self {
        case .recording:
            return "Recording"
        case .completed:
            return "Completed"
        case .interrupted:
            return "Recovered"
        case .failed:
            return "Failed"
        }
    }
}

public struct SpeechSessionMetadata: Identifiable, Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var id: UUID
    public var title: String
    public var isTitleCustomized: Bool
    public var sourceKind: SpeechSessionSourceKind
    public var sourceDescription: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var duration: TimeInterval
    public var status: SpeechSessionStatus
    public var transcriptionModelName: String?
    public var transcriptionSelectionStorageValue: String?
    public var diarizationModelName: String?
    public var diarizationSelectionStorageValue: String?
    public var segmentCount: Int
    public var wordCount: Int
    public var speakerCount: Int
    public var speakerDisplayNames: [String]
    public var transcriptExcerpt: String
    public var audioFilename: String?
    public var audioByteSize: Int64?
    public var bundleByteSize: Int64

    public init(
        schemaVersion: Int = SpeechSessionMetadata.currentSchemaVersion,
        id: UUID = UUID(),
        title: String,
        isTitleCustomized: Bool = false,
        sourceKind: SpeechSessionSourceKind,
        sourceDescription: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        duration: TimeInterval = 0,
        status: SpeechSessionStatus = .completed,
        transcriptionModelName: String? = nil,
        transcriptionSelectionStorageValue: String? = nil,
        diarizationModelName: String? = nil,
        diarizationSelectionStorageValue: String? = nil,
        segmentCount: Int = 0,
        wordCount: Int = 0,
        speakerCount: Int = 0,
        speakerDisplayNames: [String] = [],
        transcriptExcerpt: String = "",
        audioFilename: String? = nil,
        audioByteSize: Int64? = nil,
        bundleByteSize: Int64 = 0
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.title = title
        self.isTitleCustomized = isTitleCustomized
        self.sourceKind = sourceKind
        self.sourceDescription = sourceDescription
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.duration = max(0, duration)
        self.status = status
        self.transcriptionModelName = transcriptionModelName
        self.transcriptionSelectionStorageValue = transcriptionSelectionStorageValue
        self.diarizationModelName = diarizationModelName
        self.diarizationSelectionStorageValue = diarizationSelectionStorageValue
        self.segmentCount = max(0, segmentCount)
        self.wordCount = max(0, wordCount)
        self.speakerCount = max(0, speakerCount)
        self.speakerDisplayNames = speakerDisplayNames
        self.transcriptExcerpt = transcriptExcerpt
        self.audioFilename = audioFilename
        self.audioByteSize = audioByteSize
        self.bundleByteSize = max(0, bundleByteSize)
    }

    public static func defaultTitle(
        sourceKind: SpeechSessionSourceKind,
        sourceDescription: String? = nil,
        createdAt: Date = Date()
    ) -> String {
        if sourceKind == .file,
           let sourceDescription = sourceDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sourceDescription.isEmpty {
            let baseName = URL(fileURLWithPath: sourceDescription).deletingPathExtension().lastPathComponent
            if !baseName.isEmpty {
                return baseName
            }
            return sourceDescription
        }

        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return "\(sourceKind.displayName) · \(formatter.string(from: createdAt))"
    }
}

public struct SpeechSessionPayload: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var analysisResult: SpeechAnalysisResult
    public var speakerIdentityMap: SpeakerIdentityMap

    public init(
        schemaVersion: Int = SpeechSessionPayload.currentSchemaVersion,
        analysisResult: SpeechAnalysisResult,
        speakerIdentityMap: SpeakerIdentityMap = SpeakerIdentityMap()
    ) {
        self.schemaVersion = schemaVersion
        self.analysisResult = analysisResult
        self.speakerIdentityMap = speakerIdentityMap
    }
}

public struct SpeechSession: Identifiable, Codable, Hashable, Sendable {
    public var metadata: SpeechSessionMetadata
    public var payload: SpeechSessionPayload

    public var id: UUID { metadata.id }

    public init(metadata: SpeechSessionMetadata, payload: SpeechSessionPayload) {
        self.metadata = metadata
        self.payload = payload
    }

    public var rawDisplayTranscript: Transcript {
        payload.analysisResult.speakerAttributedTranscript
            ?? payload.analysisResult.transcript
            ?? Transcript()
    }

    public var displayTranscript: Transcript {
        rawDisplayTranscript.applying(payload.speakerIdentityMap)
    }

    public var mappedAnalysisResult: SpeechAnalysisResult {
        payload.analysisResult.applying(payload.speakerIdentityMap)
    }
}

public struct SpeechSessionIndex: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var updatedAt: Date
    public var sessions: [SpeechSessionMetadata]

    public init(
        schemaVersion: Int = SpeechSessionIndex.currentSchemaVersion,
        updatedAt: Date = Date(),
        sessions: [SpeechSessionMetadata] = []
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.sessions = sessions
    }
}

public enum SpeechSessionStoreError: Error, LocalizedError, Sendable {
    case sessionNotFound(UUID)
    case invalidAudioFilename(String)

    public var errorDescription: String? {
        switch self {
        case .sessionNotFound(let id):
            return "Saved speech session \(id.uuidString) could not be found."
        case .invalidAudioFilename(let filename):
            return "Invalid session audio filename: \(filename)"
        }
    }
}

public actor SpeechSessionStore {
    public static let indexFilename = "index.json"
    public static let metadataFilename = "session.json"
    public static let payloadFilename = "analysis.json"

    public nonisolated let rootDirectory: URL
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(
        root: URL,
        fileManager: FileManager = .default
    ) {
        self.rootDirectory = root
        self.fileManager = fileManager

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    public nonisolated func sessionDirectory(for id: UUID) -> URL {
        rootDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    public nonisolated func metadataFileURL(for id: UUID) -> URL {
        sessionDirectory(for: id).appendingPathComponent(Self.metadataFilename)
    }

    public nonisolated func payloadFileURL(for id: UUID) -> URL {
        sessionDirectory(for: id).appendingPathComponent(Self.payloadFilename)
    }

    public nonisolated func indexFileURL() -> URL {
        rootDirectory.appendingPathComponent(Self.indexFilename)
    }

    public nonisolated func audioFileURL(for id: UUID, filename: String) -> URL {
        let sanitized = URL(fileURLWithPath: filename).lastPathComponent
        return sessionDirectory(for: id).appendingPathComponent(sanitized)
    }

    public func listSessions(matching query: String? = nil) throws -> [SpeechSessionMetadata] {
        let sessions = try loadOrRebuildIndex()
        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedQuery.isEmpty else {
            return sessions
        }

        return sessions.filter { metadata in
            if metadataMatchesQuery(metadata, query: trimmedQuery) {
                return true
            }
            if let payload = try? loadPayload(id: metadata.id) {
                let transcript = (payload.analysisResult.speakerAttributedTranscript
                    ?? payload.analysisResult.transcript)?
                    .applying(payload.speakerIdentityMap)
                if let text = transcript?.text,
                   text.localizedCaseInsensitiveContains(trimmedQuery) {
                    return true
                }
            }
            return false
        }
    }

    public func loadSession(id: UUID) throws -> SpeechSession {
        let metadataURL = metadataFileURL(for: id)
        let payloadURL = payloadFileURL(for: id)
        guard fileManager.fileExists(atPath: metadataURL.path),
              fileManager.fileExists(atPath: payloadURL.path) else {
            throw SpeechSessionStoreError.sessionNotFound(id)
        }

        let metadataData = try Data(contentsOf: metadataURL)
        let payloadData = try Data(contentsOf: payloadURL)
        let metadata = try decoder.decode(SpeechSessionMetadata.self, from: metadataData)
        let payload = try decoder.decode(SpeechSessionPayload.self, from: payloadData)
        return SpeechSession(metadata: metadata, payload: payload)
    }

    @discardableResult
    public func saveSession(_ session: SpeechSession) throws -> SpeechSessionMetadata {
        let directory = sessionDirectory(for: session.id)
        try ensureDirectoryExists(rootDirectory)
        try ensureDirectoryExists(directory)

        let payloadData = try encoder.encode(session.payload)
        try payloadData.write(to: payloadFileURL(for: session.id), options: .atomic)

        var incomingMetadata = session.metadata
        if !incomingMetadata.isTitleCustomized,
           let existingData = try? Data(contentsOf: metadataFileURL(for: session.id)),
           let existingMetadata = try? decoder.decode(SpeechSessionMetadata.self, from: existingData),
           existingMetadata.isTitleCustomized {
            incomingMetadata.title = existingMetadata.title
            incomingMetadata.isTitleCustomized = true
        }

        var metadata = refreshedMetadata(from: incomingMetadata, payload: session.payload)
        let preliminaryData = try encoder.encode(metadata)
        try preliminaryData.write(to: metadataFileURL(for: session.id), options: .atomic)

        let bundleBytes = directoryByteSize(at: directory)
        if bundleBytes != metadata.bundleByteSize {
            metadata.bundleByteSize = bundleBytes
            let updatedData = try encoder.encode(metadata)
            try updatedData.write(to: metadataFileURL(for: session.id), options: .atomic)
        }

        try upsertIndexEntry(metadata)
        return metadata
    }

    @discardableResult
    public func updateMetadata(
        id: UUID,
        title: String? = nil,
        isTitleCustomized: Bool? = nil,
        status: SpeechSessionStatus? = nil,
        audioFilename: String?? = nil
    ) throws -> SpeechSessionMetadata {
        let metadataURL = metadataFileURL(for: id)
        guard fileManager.fileExists(atPath: metadataURL.path) else {
            throw SpeechSessionStoreError.sessionNotFound(id)
        }

        var metadata = try decoder.decode(SpeechSessionMetadata.self, from: Data(contentsOf: metadataURL))
        if let title {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                metadata.title = trimmed
            }
        }
        if let isTitleCustomized {
            metadata.isTitleCustomized = isTitleCustomized
        }
        if let status {
            metadata.status = status
        }
        if let audioFilename {
            if let value = audioFilename {
                let sanitized = URL(fileURLWithPath: value).lastPathComponent
                guard !sanitized.isEmpty else {
                    throw SpeechSessionStoreError.invalidAudioFilename(value)
                }
                metadata.audioFilename = sanitized
            } else {
                metadata.audioFilename = nil
            }
        }

        metadata.updatedAt = Date()
        metadata.audioByteSize = resolveAudioByteSize(id: id, audioFilename: metadata.audioFilename)
        metadata.bundleByteSize = directoryByteSize(at: sessionDirectory(for: id))

        let data = try encoder.encode(metadata)
        try data.write(to: metadataURL, options: .atomic)
        try upsertIndexEntry(metadata)
        return metadata
    }

    @discardableResult
    public func updateSpeakerIdentityMap(
        id: UUID,
        speakerIdentityMap: SpeakerIdentityMap
    ) throws -> SpeechSession {
        var session = try loadSession(id: id)
        session.payload.speakerIdentityMap = speakerIdentityMap
        session.metadata.updatedAt = Date()
        let savedMetadata = try saveSession(session)
        session.metadata = savedMetadata
        return session
    }

    @discardableResult
    public func deleteAudio(for id: UUID) throws -> SpeechSessionMetadata {
        let metadataURL = metadataFileURL(for: id)
        guard fileManager.fileExists(atPath: metadataURL.path) else {
            throw SpeechSessionStoreError.sessionNotFound(id)
        }

        var metadata = try decoder.decode(SpeechSessionMetadata.self, from: Data(contentsOf: metadataURL))
        if let filename = metadata.audioFilename {
            let url = audioFileURL(for: id, filename: filename)
            if fileManager.fileExists(atPath: url.path) {
                try fileManager.removeItem(at: url)
            }
        }
        metadata.audioFilename = nil
        metadata.audioByteSize = nil
        metadata.updatedAt = Date()
        metadata.bundleByteSize = directoryByteSize(at: sessionDirectory(for: id))

        let data = try encoder.encode(metadata)
        try data.write(to: metadataURL, options: .atomic)
        try upsertIndexEntry(metadata)
        return metadata
    }

    public func deleteSession(id: UUID) throws {
        let directory = sessionDirectory(for: id)
        if fileManager.fileExists(atPath: directory.path) {
            try fileManager.removeItem(at: directory)
        }
        try removeIndexEntry(id: id)
    }

    @discardableResult
    public func markInterruptedRecordings() throws -> Int {
        var sessions = try loadOrRebuildIndex()
        var recoveredCount = 0

        for index in sessions.indices where sessions[index].status == .recording {
            let id = sessions[index].id
            var metadata = sessions[index]
            metadata.status = .interrupted
            metadata.updatedAt = Date()
            metadata.audioByteSize = resolveAudioByteSize(id: id, audioFilename: metadata.audioFilename)
            metadata.bundleByteSize = directoryByteSize(at: sessionDirectory(for: id))
            let data = try encoder.encode(metadata)
            try data.write(to: metadataFileURL(for: id), options: .atomic)
            sessions[index] = metadata
            recoveredCount += 1
        }

        if recoveredCount > 0 {
            try writeIndex(sessions)
        }
        return recoveredCount
    }

    @discardableResult
    public func rebuildIndex() throws -> [SpeechSessionMetadata] {
        guard fileManager.fileExists(atPath: rootDirectory.path) else {
            return []
        }

        let entries = try fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )

        var sessions: [SpeechSessionMetadata] = []
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true else { continue }

            let metadataURL = entry.appendingPathComponent(Self.metadataFilename)
            guard fileManager.fileExists(atPath: metadataURL.path),
                  let data = try? Data(contentsOf: metadataURL),
                  var metadata = try? decoder.decode(SpeechSessionMetadata.self, from: data)
            else {
                continue
            }

            metadata.audioByteSize = resolveAudioByteSize(id: metadata.id, audioFilename: metadata.audioFilename)
            metadata.bundleByteSize = directoryByteSize(at: entry)
            sessions.append(metadata)
        }

        sessions.sort(by: Self.sessionSortOrder)
        try writeIndex(sessions)
        return sessions
    }

    public func totalStorageBytes() throws -> Int64 {
        let sessions = try loadOrRebuildIndex()
        return sessions.reduce(0) { $0 + $1.bundleByteSize }
    }

    private func loadPayload(id: UUID) throws -> SpeechSessionPayload {
        let data = try Data(contentsOf: payloadFileURL(for: id))
        return try decoder.decode(SpeechSessionPayload.self, from: data)
    }

    private func loadOrRebuildIndex() throws -> [SpeechSessionMetadata] {
        let indexURL = indexFileURL()
        if fileManager.fileExists(atPath: indexURL.path),
           let data = try? Data(contentsOf: indexURL),
           let index = try? decoder.decode(SpeechSessionIndex.self, from: data) {
            return index.sessions.sorted(by: Self.sessionSortOrder)
        }
        return try rebuildIndex()
    }

    private func upsertIndexEntry(_ metadata: SpeechSessionMetadata) throws {
        var sessions = try loadOrRebuildIndex()
        if let existingIndex = sessions.firstIndex(where: { $0.id == metadata.id }) {
            sessions[existingIndex] = metadata
        } else {
            sessions.append(metadata)
        }
        sessions.sort(by: Self.sessionSortOrder)
        try writeIndex(sessions)
    }

    private func removeIndexEntry(id: UUID) throws {
        var sessions = try loadOrRebuildIndex()
        sessions.removeAll { $0.id == id }
        try writeIndex(sessions)
    }

    private func writeIndex(_ sessions: [SpeechSessionMetadata]) throws {
        try ensureDirectoryExists(rootDirectory)
        let index = SpeechSessionIndex(
            updatedAt: Date(),
            sessions: sessions.sorted(by: Self.sessionSortOrder)
        )
        let data = try encoder.encode(index)
        try data.write(to: indexFileURL(), options: .atomic)
    }

    private func ensureDirectoryExists(_ directory: URL) throws {
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    private func refreshedMetadata(
        from base: SpeechSessionMetadata,
        payload: SpeechSessionPayload
    ) -> SpeechSessionMetadata {
        var metadata = base
        let rawTranscript = payload.analysisResult.speakerAttributedTranscript
            ?? payload.analysisResult.transcript
            ?? Transcript()
        let mappedTranscript = rawTranscript.applying(payload.speakerIdentityMap)
        let mappedDiarization = payload.analysisResult.diarization?.applying(payload.speakerIdentityMap)

        let text = mappedTranscript.text.trimmingCharacters(in: .whitespacesAndNewlines)
        metadata.segmentCount = mappedTranscript.segments.count
        metadata.wordCount = Self.wordCount(in: text)
        metadata.transcriptExcerpt = Self.makeExcerpt(from: text)

        let inferredDuration = Self.inferredDuration(
            metadataDuration: base.duration,
            transcript: mappedTranscript,
            diarization: mappedDiarization
        )
        metadata.duration = inferredDuration

        let speakerNames = Self.orderedSpeakerDisplayNames(
            transcript: mappedTranscript,
            diarization: mappedDiarization,
            identityMap: payload.speakerIdentityMap
        )
        metadata.speakerDisplayNames = speakerNames
        metadata.speakerCount = speakerNames.count

        if !metadata.isTitleCustomized,
           metadata.sourceKind != .file,
           let suggested = Self.suggestedAutoTitle(from: text) {
            metadata.title = suggested
        }

        metadata.audioByteSize = resolveAudioByteSize(id: metadata.id, audioFilename: metadata.audioFilename)
        metadata.bundleByteSize = directoryByteSize(at: sessionDirectory(for: metadata.id))
        return metadata
    }

    private func resolveAudioByteSize(id: UUID, audioFilename: String?) -> Int64? {
        guard let audioFilename, !audioFilename.isEmpty else { return nil }
        let url = audioFileURL(for: id, filename: audioFilename)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return values?.fileSize.map(Int64.init)
    }

    private func directoryByteSize(at directory: URL) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else {
                continue
            }
            total += Int64(size)
        }
        return total
    }

    private func metadataMatchesQuery(_ metadata: SpeechSessionMetadata, query: String) -> Bool {
        if metadata.title.localizedCaseInsensitiveContains(query) {
            return true
        }
        if metadata.transcriptExcerpt.localizedCaseInsensitiveContains(query) {
            return true
        }
        if let sourceDescription = metadata.sourceDescription,
           sourceDescription.localizedCaseInsensitiveContains(query) {
            return true
        }
        if let modelName = metadata.transcriptionModelName,
           modelName.localizedCaseInsensitiveContains(query) {
            return true
        }
        if metadata.speakerDisplayNames.contains(where: { $0.localizedCaseInsensitiveContains(query) }) {
            return true
        }
        return false
    }

    private static func sessionSortOrder(_ lhs: SpeechSessionMetadata, _ rhs: SpeechSessionMetadata) -> Bool {
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt > rhs.createdAt
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private static func wordCount(in text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return text.split(whereSeparator: \.isWhitespace).count
    }

    private static func makeExcerpt(from text: String, maxCharacters: Int = 240) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > maxCharacters else {
            return collapsed
        }
        let endIndex = collapsed.index(collapsed.startIndex, offsetBy: maxCharacters)
        return String(collapsed[..<endIndex]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static func suggestedAutoTitle(from text: String, maxCharacters: Int = 56) -> String? {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count >= 8 else {
            return nil
        }

        let firstSentence: String
        if let punctuationIndex = collapsed.firstIndex(where: { $0 == "." || $0 == "?" || $0 == "!" }) {
            let candidate = String(collapsed[...punctuationIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            firstSentence = candidate.count >= 8 ? candidate : collapsed
        } else {
            firstSentence = collapsed
        }

        if firstSentence.count <= maxCharacters {
            return firstSentence
        }

        let cutoff = firstSentence.index(firstSentence.startIndex, offsetBy: maxCharacters)
        let prefix = String(firstSentence[..<cutoff])
        if let lastSpace = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: lastSpace) >= 16 {
            return String(prefix[..<lastSpace]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return prefix.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static func inferredDuration(
        metadataDuration: TimeInterval,
        transcript: Transcript,
        diarization: DiarizationResult?
    ) -> TimeInterval {
        let segmentEnd = transcript.segments.map(\.endTime).max() ?? 0
        let transcriptDuration = transcript.duration ?? 0
        let diarizationDuration = diarization?.duration ?? 0
        return max(0, metadataDuration, segmentEnd, transcriptDuration, diarizationDuration)
    }

    private static func orderedSpeakerDisplayNames(
        transcript: Transcript,
        diarization: DiarizationResult?,
        identityMap: SpeakerIdentityMap
    ) -> [String] {
        var orderedIDs: [SpeakerID] = []
        var seen = Set<SpeakerID>()

        func append(_ id: SpeakerID?) {
            guard let id else { return }
            let canonical = identityMap.canonicalID(for: id)
            if seen.insert(canonical).inserted {
                orderedIDs.append(canonical)
            }
        }

        for segment in transcript.segments {
            append(segment.speaker)
            for word in segment.words {
                append(word.speaker)
            }
        }
        if let diarization {
            for speaker in diarization.speakers {
                append(speaker.id)
            }
            for turn in diarization.turns {
                append(turn.speaker)
            }
        }

        let diarizationLabelsByID: [SpeakerID: String] = (diarization?.speakers ?? []).reduce(into: [:]) { result, speaker in
            if let label = speaker.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                result[speaker.id] = label
            }
        }

        return orderedIDs.map { id in
            if let custom = identityMap.customDisplayName(for: id) {
                return custom
            }
            if let label = diarizationLabelsByID[id] {
                return label
            }
            return SpeakerIdentityMap.defaultDisplayName(for: id)
        }
    }
}
