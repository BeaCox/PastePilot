import Foundation
import GRDB

public struct HistoryBackupResult: Equatable, Sendable {
    public let archiveURL: URL
}

public struct HistoryRestoreResult: Equatable, Sendable {
    public let preRestoreBackupURL: URL
}

public enum HistoryBackupError: LocalizedError {
    case missingDatabase
    case missingManifest
    case invalidManifest
    case unsupportedSchemaVersion(Int)
    case invalidArchiveLayout(String)
    case archiveCommandFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingDatabase:
            "History database is missing."
        case .missingManifest:
            "Backup manifest is missing."
        case .invalidManifest:
            "Backup manifest is invalid."
        case .unsupportedSchemaVersion(let version):
            "Backup schema version \(version) is not supported."
        case .invalidArchiveLayout(let reason):
            "Backup archive layout is invalid: \(reason)"
        case .archiveCommandFailed(let message):
            "Backup archive command failed: \(message)"
        }
    }
}

public struct HistoryBackupService {
    private struct BackupManifest: Codable {
        static let archiveKind = "PastePilotBackup"
        static let currentSchemaVersion = 1

        let kind: String
        let schemaVersion: Int
        let createdAt: Date

        init(createdAt: Date = Date()) {
            self.kind = Self.archiveKind
            self.schemaVersion = Self.currentSchemaVersion
            self.createdAt = createdAt
        }
    }

    private enum Path {
        static let manifest = "manifest.json"
        static let database = "history.sqlite"
        static let images = "images"
        static let text = "text"
        static let sqliteWAL = "history.sqlite-wal"
        static let sqliteSHM = "history.sqlite-shm"
    }

    public let dataDirectoryURL: URL
    private let fileManager: FileManager

    public init(
        dataDirectoryURL: URL,
        fileManager: FileManager = .default
    ) {
        self.dataDirectoryURL = dataDirectoryURL
        self.fileManager = fileManager
    }

    public func exportBackup(to archiveURL: URL) throws -> HistoryBackupResult {
        try exportBackup(to: archiveURL) { sourceDatabaseURL, destinationDatabaseURL in
            try fileManager.copyItem(
                at: sourceDatabaseURL,
                to: destinationDatabaseURL
            )
        }
    }

    public func exportBackup(
        to archiveURL: URL,
        copyDatabase: (_ sourceDatabaseURL: URL, _ destinationDatabaseURL: URL) throws -> Void
    ) throws -> HistoryBackupResult {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { try? fileManager.removeItem(at: temporaryDirectory) }

        let backupRoot = temporaryDirectory.appendingPathComponent(
            "PastePilotBackup",
            isDirectory: true
        )
        try fileManager.createDirectory(
            at: backupRoot,
            withIntermediateDirectories: true
        )
        try fileManager.createDirectory(
            at: backupRoot.appendingPathComponent(Path.images, isDirectory: true),
            withIntermediateDirectories: true
        )
        try fileManager.createDirectory(
            at: backupRoot.appendingPathComponent(Path.text, isDirectory: true),
            withIntermediateDirectories: true
        )

        try writeManifest(to: backupRoot)
        let sourceDatabaseURL = dataDirectoryURL.appendingPathComponent(Path.database)
        guard fileManager.fileExists(atPath: sourceDatabaseURL.path) else {
            throw HistoryBackupError.missingDatabase
        }
        try copyDatabase(
            sourceDatabaseURL,
            backupRoot.appendingPathComponent(Path.database)
        )
        try copyDirectoryContents(
            from: dataDirectoryURL.appendingPathComponent(
                Path.images,
                isDirectory: true
            ),
            to: backupRoot.appendingPathComponent(Path.images, isDirectory: true)
        )
        try copyDirectoryContents(
            from: dataDirectoryURL.appendingPathComponent(
                Path.text,
                isDirectory: true
            ),
            to: backupRoot.appendingPathComponent(Path.text, isDirectory: true)
        )

        let stagedArchiveURL = temporaryDirectory.appendingPathComponent("backup.zip")
        try runDitto(arguments: [
            "-c",
            "-k",
            "--norsrc",
            backupRoot.path,
            stagedArchiveURL.path
        ])
        if fileManager.fileExists(atPath: archiveURL.path) {
            _ = try fileManager.replaceItemAt(archiveURL, withItemAt: stagedArchiveURL)
        } else {
            try fileManager.moveItem(at: stagedArchiveURL, to: archiveURL)
        }
        return HistoryBackupResult(archiveURL: archiveURL)
    }

    public func restoreBackup(
        from archiveURL: URL,
        preRestoreBackupDirectoryURL: URL? = nil
    ) throws -> HistoryRestoreResult {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { try? fileManager.removeItem(at: temporaryDirectory) }

        let extractionURL = temporaryDirectory.appendingPathComponent(
            "ExtractedBackup",
            isDirectory: true
        )
        try fileManager.createDirectory(
            at: extractionURL,
            withIntermediateDirectories: true
        )
        try runDitto(arguments: ["-x", "-k", archiveURL.path, extractionURL.path])

        let backupRoot = try validatedBackupRoot(in: extractionURL)
        let preRestoreBackupURL = try makePreRestoreBackupURL(
            in: preRestoreBackupDirectoryURL
        )
        _ = try exportBackup(to: preRestoreBackupURL)
        try replaceLocalData(with: backupRoot)

        return HistoryRestoreResult(preRestoreBackupURL: preRestoreBackupURL)
    }

    private func writeManifest(to backupRoot: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(BackupManifest())
        try data.write(
            to: backupRoot.appendingPathComponent(Path.manifest),
            options: .atomic
        )
    }

    private func copyDirectoryContents(from source: URL, to destination: URL) throws {
        guard fileManager.fileExists(atPath: source.path) else { return }
        let children = try fileManager.contentsOfDirectory(
            at: source,
            includingPropertiesForKeys: nil
        )
        for child in children {
            try fileManager.copyItem(
                at: child,
                to: destination.appendingPathComponent(child.lastPathComponent)
            )
        }
    }

    private func replaceLocalData(with backupRoot: URL) throws {
        try fileManager.createDirectory(
            at: dataDirectoryURL,
            withIntermediateDirectories: true
        )

        let stagingDirectory = dataDirectoryURL.appendingPathComponent(
            ".restore-staging-\(UUID().uuidString)",
            isDirectory: true
        )
        let rollbackDirectory = dataDirectoryURL.appendingPathComponent(
            ".restore-rollback-\(UUID().uuidString)",
            isDirectory: true
        )
        defer {
            try? fileManager.removeItem(at: stagingDirectory)
            try? fileManager.removeItem(at: rollbackDirectory)
        }

        try fileManager.createDirectory(
            at: stagingDirectory,
            withIntermediateDirectories: true
        )
        try fileManager.createDirectory(
            at: rollbackDirectory,
            withIntermediateDirectories: true
        )

        let replacementEntries = [Path.database, Path.images, Path.text]
        for entry in replacementEntries {
            try fileManager.copyItem(
                at: backupRoot.appendingPathComponent(entry),
                to: stagingDirectory.appendingPathComponent(entry)
            )
        }

        let livePaths = [
            Path.database,
            Path.sqliteWAL,
            Path.sqliteSHM,
            Path.images,
            Path.text
        ]
        var movedLiveEntries: [String] = []
        do {
            for entry in livePaths {
                let source = dataDirectoryURL.appendingPathComponent(entry)
                guard fileManager.fileExists(atPath: source.path) else { continue }
                try fileManager.moveItem(
                    at: source,
                    to: rollbackDirectory.appendingPathComponent(entry)
                )
                movedLiveEntries.append(entry)
            }
            for entry in replacementEntries {
                try fileManager.moveItem(
                    at: stagingDirectory.appendingPathComponent(entry),
                    to: dataDirectoryURL.appendingPathComponent(entry)
                )
            }
        } catch {
            for entry in replacementEntries {
                let destination = dataDirectoryURL.appendingPathComponent(entry)
                if fileManager.fileExists(atPath: destination.path) {
                    try? fileManager.removeItem(at: destination)
                }
            }
            for entry in movedLiveEntries {
                let backup = rollbackDirectory.appendingPathComponent(entry)
                let destination = dataDirectoryURL.appendingPathComponent(entry)
                if fileManager.fileExists(atPath: backup.path) {
                    try? fileManager.moveItem(at: backup, to: destination)
                }
            }
            throw error
        }
    }

    private func makePreRestoreBackupURL(
        in directoryURL: URL?
    ) throws -> URL {
        let directory = directoryURL ?? dataDirectoryURL
            .deletingLastPathComponent()
            .appendingPathComponent("PastePilot Pre-Restore Backups", isDirectory: true)
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )

        let baseName = "PastePilot-PreRestore-\(timestampForFileName())"
        var candidate = directory.appendingPathComponent("\(baseName).zip")
        var suffix = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName)-\(suffix).zip")
            suffix += 1
        }
        return candidate
    }

    private func validatedBackupRoot(in extractionURL: URL) throws -> URL {
        if fileManager.fileExists(
            atPath: extractionURL.appendingPathComponent(Path.manifest).path
        ) {
            try validateBackupRoot(extractionURL)
            return extractionURL
        }

        let children = try fileManager.contentsOfDirectory(
            at: extractionURL,
            includingPropertiesForKeys: [.isDirectoryKey]
        )
        let directoryChildren = try children.filter { child in
            try resourceValues(for: child).isDirectory == true
        }
        guard directoryChildren.count == 1,
              fileManager.fileExists(
                atPath: directoryChildren[0]
                    .appendingPathComponent(Path.manifest)
                    .path
              ) else {
            throw HistoryBackupError.missingManifest
        }

        try validateBackupRoot(directoryChildren[0])
        return directoryChildren[0]
    }

    private func validateBackupRoot(_ root: URL) throws {
        let manifestURL = root.appendingPathComponent(Path.manifest)
        try requireRegularFile(manifestURL)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest: BackupManifest
        do {
            manifest = try decoder.decode(
                BackupManifest.self,
                from: Data(contentsOf: manifestURL)
            )
        } catch {
            throw HistoryBackupError.invalidManifest
        }
        guard manifest.kind == BackupManifest.archiveKind else {
            throw HistoryBackupError.invalidManifest
        }
        guard manifest.schemaVersion == BackupManifest.currentSchemaVersion else {
            throw HistoryBackupError.unsupportedSchemaVersion(manifest.schemaVersion)
        }

        let allowedTopLevelPaths = Set([
            Path.manifest,
            Path.database,
            Path.images,
            Path.text
        ])
        let topLevelChildren = try fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [
                .isDirectoryKey,
                .isRegularFileKey,
                .isSymbolicLinkKey
            ]
        )
        let unexpectedPaths = Set(topLevelChildren.map(\.lastPathComponent))
            .subtracting(allowedTopLevelPaths)
        guard unexpectedPaths.isEmpty else {
            throw HistoryBackupError.invalidArchiveLayout(
                "Unexpected top-level paths: \(unexpectedPaths.sorted().joined(separator: ", "))"
            )
        }

        let databaseURL = root.appendingPathComponent(Path.database)
        try requireRegularFile(databaseURL)
        try validateSQLiteDatabase(at: databaseURL)
        try requireDirectory(root.appendingPathComponent(Path.images, isDirectory: true))
        try requireDirectory(root.appendingPathComponent(Path.text, isDirectory: true))
        try requireFlatRegularFiles(
            in: root.appendingPathComponent(Path.images, isDirectory: true)
        )
        try requireFlatRegularFiles(
            in: root.appendingPathComponent(Path.text, isDirectory: true)
        )
    }

    private func validateSQLiteDatabase(at databaseURL: URL) throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA query_only = ON")
        }
        let isValid: Bool
        do {
            let dbQueue = try DatabaseQueue(
                path: databaseURL.path,
                configuration: configuration
            )
            isValid = try dbQueue.read { db in
                let integrity = try String.fetchOne(db, sql: "PRAGMA quick_check")
                let hasItemsTable = try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'items')"
                ) ?? false
                return integrity == "ok" && hasItemsTable
            }
        } catch {
            throw HistoryBackupError.invalidArchiveLayout(
                "history.sqlite is not a valid PastePilot database"
            )
        }
        guard isValid else {
            throw HistoryBackupError.invalidArchiveLayout(
                "history.sqlite is not a valid PastePilot database"
            )
        }
    }

    private func requireRegularFile(_ url: URL) throws {
        guard fileManager.fileExists(atPath: url.path) else {
            throw HistoryBackupError.invalidArchiveLayout(
                "\(url.lastPathComponent) is missing"
            )
        }
        let values = try resourceValues(for: url)
        guard values.isSymbolicLink != true,
              values.isRegularFile == true else {
            throw HistoryBackupError.invalidArchiveLayout(
                "\(url.lastPathComponent) must be a regular file"
            )
        }
    }

    private func requireDirectory(_ url: URL) throws {
        guard fileManager.fileExists(atPath: url.path) else {
            throw HistoryBackupError.invalidArchiveLayout(
                "\(url.lastPathComponent) is missing"
            )
        }
        let values = try resourceValues(for: url)
        guard values.isSymbolicLink != true,
              values.isDirectory == true else {
            throw HistoryBackupError.invalidArchiveLayout(
                "\(url.lastPathComponent) must be a directory"
            )
        }
    }

    private func requireFlatRegularFiles(in directoryURL: URL) throws {
        let children = try fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [
                .isDirectoryKey,
                .isRegularFileKey,
                .isSymbolicLinkKey
            ]
        )
        for child in children {
            let values = try resourceValues(for: child)
            guard values.isSymbolicLink != true,
                  values.isRegularFile == true else {
                throw HistoryBackupError.invalidArchiveLayout(
                    "\(directoryURL.lastPathComponent)/\(child.lastPathComponent) must be a regular file"
                )
            }
        }
    }

    private func resourceValues(for url: URL) throws -> URLResourceValues {
        try url.resourceValues(
            forKeys: [
                .isDirectoryKey,
                .isRegularFileKey,
                .isSymbolicLinkKey
            ]
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent(
                "PastePilotBackup-\(UUID().uuidString)",
                isDirectory: true
            )
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        return directory
    }

    private func timestampForFileName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    private func runDitto(arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments

        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe

        try process.run()
        let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let message = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let details: String
            if let message, !message.isEmpty {
                details = message
            } else {
                details = "ditto exited with \(process.terminationStatus)"
            }
            throw HistoryBackupError.archiveCommandFailed(
                details
            )
        }
    }
}
