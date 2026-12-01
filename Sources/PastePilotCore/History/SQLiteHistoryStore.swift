import Foundation
import GRDB
import os

public final class SQLiteHistoryStore: @unchecked Sendable {
    public enum SQLiteHistoryError: Error {
        case legacyUnrecoverable
        case searchUnavailable
    }

    struct SaveCache {
        var lastDataVersion: Int64?
        var fingerprintsByID: [String: String] = [:]
        var itemsByID: [UUID: ClipboardItem] = [:]
        var indexedIDs: Set<String>?

        mutating func invalidate() {
            lastDataVersion = nil
            fingerprintsByID.removeAll()
            itemsByID.removeAll()
            indexedIDs = nil
        }
    }

    private struct PoolState {
        var dbPool: DatabasePool?
        var saveCache = SaveCache()
    }

    private let dataDirectoryURL: URL
    private let databaseURL: URL
    let textDirectoryURL: URL
    let protectedHistoryVault: ProtectedHistoryVault
    private let state = OSAllocatedUnfairLock(initialState: PoolState())

    init(
        dataDirectoryURL: URL,
        databaseURL: URL,
        textDirectoryURL: URL,
        protectedHistoryVault: ProtectedHistoryVault
    ) {
        self.dataDirectoryURL = dataDirectoryURL
        self.databaseURL = databaseURL
        self.textDirectoryURL = textDirectoryURL
        self.protectedHistoryVault = protectedHistoryVault
    }

    func load(
        includeHeavyPayloads: Bool = true,
        legacyLoader: () -> HistoryRepository.LegacyLoadResult?,
        legacyNormalizer: ([ClipboardItem]) -> [ClipboardItem]
    ) throws -> HistoryRepository.LoadResult {
        let dbPool = try databasePool()
        var importedSource: HistoryRepository.LoadSource?

        try dbPool.write { db in
            if try metadataValue(for: MetadataKey.legacyJSONImported, db: db) == nil {
                if let legacy = legacyLoader() {
                    guard legacy.source != .unrecoverable else {
                        throw SQLiteHistoryError.legacyUnrecoverable
                    }
                    let normalizedItems = legacyNormalizer(legacy.items)
                    try save(normalizedItems, db: db)
                    try setMetadataValue(
                        legacy.source == .backup ? "backup" : "primary",
                        for: MetadataKey.legacyJSONImported,
                        db: db
                    )
                    importedSource = legacy.source
                } else {
                    try setMetadataValue(
                        "none",
                        for: MetadataKey.legacyJSONImported,
                        db: db
                    )
                }
            }
        }

        let loaded = try dbPool.write { db -> (items: [ClipboardItem], cache: SaveCache) in
            var loaded = try loadItemsWithCache(
                db: db,
                includeHeavyPayloads: includeHeavyPayloads
            )
            if try metadataValue(for: MetadataKey.aliasRemoval, db: db) == "pending" {
                let hydrated = includeHeavyPayloads
                    ? loaded.items
                    : try loadItemsWithCache(db: db, includeHeavyPayloads: true).items
                try save(hydrated, db: db)
                try setMetadataValue(
                    "complete",
                    for: MetadataKey.aliasRemoval,
                    db: db
                )
                loaded = try loadItemsWithCache(
                    db: db,
                    includeHeavyPayloads: includeHeavyPayloads
                )
            }
            return loaded
        }
        state.withLock { poolState in
            poolState.saveCache = loaded.cache
        }
        let items = loaded.items
        let source: HistoryRepository.LoadSource
        if let importedSource {
            source = importedSource
        } else if items.isEmpty {
            source = .empty
        } else {
            source = .primary
        }
        return HistoryRepository.LoadResult(items: items, source: source)
    }

    func save(_ items: [ClipboardItem]) throws {
        let dbPool = try databasePool()
        let currentCache = state.withLock { $0.saveCache }
        let updatedCache = try dbPool.write { db -> SaveCache in
            let nextCache = try save(items, db: db, cache: currentCache)
            try setMetadataValue(
                "primary",
                for: MetadataKey.legacyJSONImported,
                db: db
            )
            return nextCache
        }
        let refreshedDataVersion = try? dbPool.read { db in
            try Int64.fetchOne(db, sql: "PRAGMA data_version")
        }
        state.withLock { poolState in
            var finalCache = updatedCache
            finalCache.lastDataVersion = refreshedDataVersion
            poolState.saveCache = finalCache
        }
    }

    func closeDatabase() throws {
        let dbPool: DatabasePool? = state.withLock { poolState in
            let pool = poolState.dbPool
            poolState.dbPool = nil
            poolState.saveCache.invalidate()
            return pool
        }

        guard let dbPool else { return }
        try dbPool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
        try dbPool.close()
    }

    func securelyCompactDatabase() throws {
        let dbPool = try databasePool()
        try dbPool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            try db.execute(sql: "VACUUM")
        }
        state.withLock { poolState in
            poolState.saveCache.invalidate()
        }
    }

    func databasePool() throws -> DatabasePool {
        try state.withLock { poolState in
            if let dbPool = poolState.dbPool {
                return dbPool
            }
            let dbPool = try openDatabase()
            poolState.dbPool = dbPool
            poolState.saveCache.invalidate()
            return dbPool
        }
    }

    private func openDatabase() throws -> DatabasePool {
        try FileManager.default.createDirectory(
            at: dataDirectoryURL,
            withIntermediateDirectories: true
        )

        var configuration = Configuration()
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            if !db.configuration.readonly {
                try db.execute(sql: "PRAGMA secure_delete = ON")
                try db.execute(sql: "PRAGMA synchronous = NORMAL")
            }
        }
        let dbPool = try DatabasePool(path: databaseURL.path, configuration: configuration)
        try dbPool.writeWithoutTransaction { db in
            try migrate(db)
        }
        return dbPool
    }
}
