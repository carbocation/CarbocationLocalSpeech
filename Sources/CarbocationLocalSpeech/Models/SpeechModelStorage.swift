import Foundation

public enum SpeechModelStorage {
    public static let carbocationSharedGroupID = "group.com.carbocation.shared"
    public static let defaultSharedGroupID = carbocationSharedGroupID

    typealias SharedGroupRootResolver = (String, FileManager) -> URL?

    public static func appSupportDirectory(
        appSupportFolderName: String,
        fileManager: FileManager = .default
    ) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(appSupportFolderName, isDirectory: true)
    }

    public static func sharedGroupRoot(
        identifier: String = defaultSharedGroupID,
        fileManager: FileManager = .default
    ) -> URL? {
        sharedGroupRoot(
            identifier: identifier,
            fileManager: fileManager,
            sharedGroupRootResolver: defaultSharedGroupRoot
        )
    }

    static func sharedGroupRoot(
        identifier: String = defaultSharedGroupID,
        fileManager: FileManager = .default,
        sharedGroupRootResolver: SharedGroupRootResolver
    ) -> URL? {
        sharedGroupRootResolver(identifier, fileManager)
    }

    public static func modelsDirectory(
        sharedGroupIdentifier: String = defaultSharedGroupID,
        appSupportFolderName: String,
        fileManager: FileManager = .default
    ) -> URL {
        modelsDirectory(
            sharedGroupIdentifier: sharedGroupIdentifier,
            appSupportFolderName: appSupportFolderName,
            fileManager: fileManager,
            sharedGroupRootResolver: defaultSharedGroupRoot
        )
    }

    static func modelsDirectory(
        sharedGroupIdentifier: String = defaultSharedGroupID,
        appSupportFolderName: String,
        fileManager: FileManager = .default,
        sharedGroupRootResolver: SharedGroupRootResolver
    ) -> URL {
        let base = sharedGroupRoot(
            identifier: sharedGroupIdentifier,
            fileManager: fileManager,
            sharedGroupRootResolver: sharedGroupRootResolver
        )
            ?? appSupportDirectory(appSupportFolderName: appSupportFolderName, fileManager: fileManager)
        return base.appendingPathComponent("SpeechModels", isDirectory: true)
    }

    public static func diarizationModelsDirectory(
        sharedGroupIdentifier: String = defaultSharedGroupID,
        appSupportFolderName: String,
        fileManager: FileManager = .default
    ) -> URL {
        diarizationModelsDirectory(
            sharedGroupIdentifier: sharedGroupIdentifier,
            appSupportFolderName: appSupportFolderName,
            fileManager: fileManager,
            sharedGroupRootResolver: defaultSharedGroupRoot
        )
    }

    static func diarizationModelsDirectory(
        sharedGroupIdentifier: String = defaultSharedGroupID,
        appSupportFolderName: String,
        fileManager: FileManager = .default,
        sharedGroupRootResolver: SharedGroupRootResolver
    ) -> URL {
        let base = sharedGroupRoot(
            identifier: sharedGroupIdentifier,
            fileManager: fileManager,
            sharedGroupRootResolver: sharedGroupRootResolver
        )
            ?? appSupportDirectory(appSupportFolderName: appSupportFolderName, fileManager: fileManager)
        return base.appendingPathComponent("DiarizationModels", isDirectory: true)
    }

    public static func fluidAudioASRModelsDirectory(
        sharedGroupIdentifier: String = defaultSharedGroupID,
        appSupportFolderName: String,
        fileManager: FileManager = .default
    ) -> URL {
        fluidAudioASRModelsDirectory(
            sharedGroupIdentifier: sharedGroupIdentifier,
            appSupportFolderName: appSupportFolderName,
            fileManager: fileManager,
            sharedGroupRootResolver: defaultSharedGroupRoot
        )
    }

    static func fluidAudioASRModelsDirectory(
        sharedGroupIdentifier: String = defaultSharedGroupID,
        appSupportFolderName: String,
        fileManager: FileManager = .default,
        sharedGroupRootResolver: SharedGroupRootResolver
    ) -> URL {
        let base = sharedGroupRoot(
            identifier: sharedGroupIdentifier,
            fileManager: fileManager,
            sharedGroupRootResolver: sharedGroupRootResolver
        )
            ?? appSupportDirectory(appSupportFolderName: appSupportFolderName, fileManager: fileManager)
        return base.appendingPathComponent("FluidAudioASRModels", isDirectory: true)
    }

    public static func legacyPerAppModelsDirectory(
        appSupportFolderName: String,
        fileManager: FileManager = .default
    ) -> URL {
        appSupportDirectory(appSupportFolderName: appSupportFolderName, fileManager: fileManager)
            .appendingPathComponent("SpeechModels", isDirectory: true)
    }

    public static func sessionsDirectory(
        appSupportFolderName: String,
        fileManager: FileManager = .default
    ) -> URL {
        appSupportDirectory(appSupportFolderName: appSupportFolderName, fileManager: fileManager)
            .appendingPathComponent("Sessions", isDirectory: true)
    }

    private static func defaultSharedGroupRoot(identifier: String, fileManager: FileManager) -> URL? {
        fileManager.containerURL(forSecurityApplicationGroupIdentifier: identifier)
    }
}
