import Foundation

public struct HistoryRepository: Sendable {
    public enum LoadSource: Sendable {
        case primary
        case backup
        case empty
        case unrecoverable
    }

    public struct LoadResult: Sendable {
        public let items: [ClipboardItem]
        public let source: LoadSource
    }

    private struct HistoryDocument: Codable {
        static let currentSchemaVersion = 1

        let schemaVersion: Int
        let items: [ClipboardItem]
    }

    public struct LegacyLoadResult: Sendable {
        public let items: [ClipboardItem]
        public let source: LoadSource
    }

    public let dataDirectoryURL: URL
    public let protectedHistoryVault: ProtectedHistoryVault
    private let sqliteStore: SQLiteHistoryStore

    private var historyURL: URL {
        dataDirectoryURL.appendingPathComponent("history.json")
    }

    private var backupURL: URL {
        dataDirectoryURL.appendingPathComponent("history.backup.json")
    }

    private var sqliteURL: URL {
        dataDirectoryURL.appendingPathComponent("history.sqlite")
    }

    private var textDirectoryURL: URL {
        dataDirectoryURL.appendingPathComponent("text", isDirectory: true)
    }

    public init(
        dataDirectoryURL: URL,
        protectedHistoryVault: ProtectedHistoryVault = ProtectedHistoryVault()
    ) {
        self.dataDirectoryURL = dataDirectoryURL
        self.protectedHistoryVault = protectedHistoryVault
        self.sqliteStore = SQLiteHistoryStore(
            dataDirectoryURL: dataDirectoryURL,
            databaseURL: dataDirectoryURL.appendingPathComponent("history.sqlite"),
            textDirectoryURL: dataDirectoryURL.appendingPathComponent(
                "text",
                isDirectory: true
            ),
            protectedHistoryVault: protectedHistoryVault
        )
    }

    public func load(includeHeavyPayloads: Bool = true) -> LoadResult {
        do {
            return try sqliteStore.load(
                includeHeavyPayloads: includeHeavyPayloads,
                legacyLoader: loadLegacyHistory,
                legacyNormalizer: normalizeLegacyItemsForSQLiteImport
            )
        } catch {
            if let legacy = loadLegacyHistory() {
                return LoadResult(items: legacy.items, source: legacy.source)
            }
            if FileManager.default.fileExists(atPath: sqliteURL.path) {
                return LoadResult(items: [], source: .unrecoverable)
            }
            return LoadResult(items: [], source: .empty)
        }
    }

    public func save(_ items: [ClipboardItem]) throws {
        try sqliteStore.save(items)
    }

    public func richText(for itemID: UUID) throws -> (rtfBase64: String?, html: String?)? {
        try sqliteStore.richText(for: itemID)
    }

    public func pasteboardRepresentations(
        for itemID: UUID
    ) throws -> [ClipboardPasteboardRepresentation] {
        try sqliteStore.pasteboardRepresentations(for: itemID)
    }

    public func matchingIDs(query: String) throws -> Set<UUID> {
        try sqliteStore.matchingIDs(query: query)
    }

    public func securelyCompactDatabase() throws {
        try sqliteStore.securelyCompactDatabase()
    }

    public func exportBackup(to archiveURL: URL) throws -> HistoryBackupResult {
        try ensureSQLiteDatabaseExists()
        try sqliteStore.closeDatabase()
        return try HistoryBackupService(
            dataDirectoryURL: dataDirectoryURL
        ).exportBackup(to: archiveURL)
    }

    public func restoreBackup(
        from archiveURL: URL,
        preRestoreBackupDirectoryURL: URL? = nil
    ) throws -> HistoryRestoreResult {
        try ensureSQLiteDatabaseExists()
        try sqliteStore.closeDatabase()
        return try HistoryBackupService(
            dataDirectoryURL: dataDirectoryURL
        ).restoreBackup(
            from: archiveURL,
            preRestoreBackupDirectoryURL: preRestoreBackupDirectoryURL
        )
    }

    public func estimatedHistoryByteCount(for items: [ClipboardItem]) -> Int64 {
        items.reduce(Int64(0)) { total, item in
            total + Self.estimatedItemByteCount(for: item)
        }
    }

    public static func estimatedItemByteCount(for item: ClipboardItem) -> Int64 {
        var total: Int64 = 256
        total += Int64(item.content.utf8.count)
        total += Int64(
            item.richTextRTFBase64?.utf8.count
                ?? item.storedRichTextRTFByteCount
                ?? 0
        )
        total += Int64(
            item.richTextHTML?.utf8.count
                ?? item.storedRichTextHTMLByteCount
                ?? 0
        )
        total += Int64(item.ocrText?.utf8.count ?? 0)
        total += Int64(item.userTitle?.utf8.count ?? 0)
        total += Int64(item.userNote?.utf8.count ?? 0)
        total += Int64(item.sourceAppName?.utf8.count ?? 0)
        total += Int64(item.sourceBundleIdentifier?.utf8.count ?? 0)
        total += Int64(item.imageSourceURL?.utf8.count ?? 0)
        total += Int64(item.imageOriginalPath?.utf8.count ?? 0)
        if let tags = item.tags {
            total += tags.reduce(Int64(0)) { $0 + Int64($1.utf8.count) }
        }
        if let filePaths = item.filePaths {
            total += filePaths.reduce(Int64(0)) { $0 + Int64($1.utf8.count) }
        }
        if let representations = item.pasteboardRepresentations {
            total += representations.reduce(Int64(0)) {
                $0 + Int64($1.data.count + $1.typeIdentifier.utf8.count)
            }
        } else if let storedByteCount = item.storedPasteboardRepresentationsByteCount {
            total += Int64(storedByteCount)
        }
        return total
    }

    public func dataDirectoryByteCount() -> Int64 {
        Self.byteCount(of: dataDirectoryURL)
    }

    private func ensureSQLiteDatabaseExists() throws {
        guard !FileManager.default.fileExists(atPath: sqliteURL.path) else {
            return
        }
        try sqliteStore.save([])
    }

    private func loadLegacyHistory() -> LegacyLoadResult? {
        if let items = decodeLegacyFile(at: historyURL) {
            return LegacyLoadResult(items: items, source: .primary)
        }
        if let items = decodeLegacyFile(at: backupURL) {
            return LegacyLoadResult(items: items, source: .backup)
        }
        if FileManager.default.fileExists(atPath: historyURL.path)
            || FileManager.default.fileExists(atPath: backupURL.path) {
            return LegacyLoadResult(items: [], source: .unrecoverable)
        }
        return nil
    }

    private func decodeLegacyFile(at url: URL) -> [ClipboardItem]? {
        guard let data = try? Data(contentsOf: url) else { return nil }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let document = try? decoder.decode(HistoryDocument.self, from: data),
           document.schemaVersion <= HistoryDocument.currentSchemaVersion {
            return document.items
        }
        return try? decoder.decode([ClipboardItem].self, from: data)
    }

    private func normalizeLegacyItemsForSQLiteImport(
        _ items: [ClipboardItem]
    ) -> [ClipboardItem] {
        let textStore = ClipboardTextStore(directoryURL: textDirectoryURL)
        return items.map { item in
            guard item.contentFileName == nil,
                  item.kind != .file,
                  item.kind != .image,
                  item.content.utf8.count > ClipboardTextStore.externalizationByteLimit else {
                return item
            }

            let processed = ClipboardTextWriteQueue.process(
                item.content,
                id: item.id,
                textStore: textStore
            )
            guard let fileName = processed.fileName else { return item }
            return item.externalizedContent(
                fileName: fileName,
                digest: processed.digest
            )
        }
    }

    private static func byteCount(of url: URL) -> Int64 {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return 0
        }
        if !isDirectory.boolValue {
            let attributes = try? fileManager.attributesOfItem(atPath: url.path)
            return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        }

        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else {
            return 0
        }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(
                forKeys: [.fileSizeKey, .isRegularFileKey]
            )
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }
}

public final class HistoryWriteQueue: @unchecked Sendable {
    private let repository: HistoryRepository
    private let debounceInterval: DispatchTimeInterval
    private let queue = DispatchQueue(
        label: "PastePilot.HistoryWriteQueue",
        qos: .utility
    )
    private let queueKey = DispatchSpecificKey<Void>()
    private var pendingItems: [ClipboardItem]?
    private var pendingCompletions: [@Sendable (Error?) -> Void] = []
    private var scheduledGeneration = 0

    public init(
        repository: HistoryRepository,
        debounceInterval: DispatchTimeInterval = .milliseconds(150)
    ) {
        self.repository = repository
        self.debounceInterval = debounceInterval
        queue.setSpecific(key: queueKey, value: ())
    }

    public func save(
        _ items: [ClipboardItem],
        completion: (@Sendable (Error?) -> Void)? = nil
    ) {
        queue.async {
            self.pendingItems = items
            if let completion {
                self.pendingCompletions.append(completion)
            }

            self.scheduledGeneration += 1
            let generation = self.scheduledGeneration
            self.queue.asyncAfter(deadline: .now() + self.debounceInterval) {
                self.writePending(ifGeneration: generation)
            }
        }
    }

    public func flush() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            scheduledGeneration += 1
            writePending()
            return
        }

        queue.sync {
            self.scheduledGeneration += 1
            self.writePending()
        }
    }

    private func writePending(ifGeneration generation: Int? = nil) {
        if let generation, generation != scheduledGeneration { return }
        guard let items = pendingItems else { return }

        pendingItems = nil
        let completions = pendingCompletions
        pendingCompletions = []

        let saveError: Error?
        do {
            try repository.save(items)
            saveError = nil
        } catch {
            saveError = error
        }

        completions.forEach { $0(saveError) }
    }
}
