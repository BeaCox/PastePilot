import AppKit
import Foundation
import GRDB
import PastePilotCore

public enum PastePilotCLIError: LocalizedError, Equatable {
    case invalidArguments(String)
    case databaseMissing(String)
    case itemNotFound(String)
    case ambiguousItem(String)
    case protectedItem
    case unsupportedCopy(String)
    case unsafeAssetPath
    case destinationExists(String)
    case archiveFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidArguments(let message): message
        case .databaseMissing(let path): "PastePilot history database not found at \(path)."
        case .itemNotFound(let selector): "No history item matches '\(selector)'."
        case .ambiguousItem(let selector): "More than one history item matches '\(selector)'; use a longer ID."
        case .protectedItem:
            "Protected item content is locked. Unlock it in PastePilot; the CLI never bypasses authentication."
        case .unsupportedCopy(let kind): "Copy is not supported for this \(kind) item."
        case .unsafeAssetPath: "History contains an unsafe external asset path."
        case .destinationExists(let path): "Destination already exists: \(path). Pass --force to replace it."
        case .archiveFailed(let message): "Backup archive failed: \(message)"
        }
    }
}

public struct PastePilotCLIItem: Codable, Equatable, Sendable {
    public let index: Int
    public let id: String
    public let kind: String
    public let createdAt: Date
    public let isPinned: Bool
    public let isProtected: Bool
    public let containsSensitiveData: Bool
    public let sourceAppName: String?
    public let title: String?
    public let note: String?
    public let tags: [String]
    public let content: String?
    public let imagePath: String?
    public let filePaths: [String]

    public var preview: String {
        let value: String
        if isProtected {
            value = title ?? "[protected]"
        } else {
            value = title ?? content ?? imagePath ?? filePaths.first ?? ""
        }
        return value
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(120)
            .description
    }
}

public struct PastePilotCLIDiagnostics: Codable, Equatable, Sendable {
    public let dataDirectory: String
    public let database: String
    public let schemaVersion: Int?
    public let integrityCheck: String
    public let itemCount: Int
    public let protectedItemCount: Int
    public let imageAssetCount: Int
    public let textAssetCount: Int
    public let retainedBytes: Int64
}

public final class PastePilotCLIHistory: @unchecked Sendable {
    public let dataDirectoryURL: URL
    private let fileManager: FileManager

    public init(
        dataDirectoryURL: URL,
        fileManager: FileManager = .default
    ) {
        self.dataDirectoryURL = dataDirectoryURL.standardizedFileURL
        self.fileManager = fileManager
    }

    public static var defaultDataDirectoryURL: URL {
        FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0].appendingPathComponent("PastePilot", isDirectory: true)
    }

    public func search(_ rawQuery: String, limit: Int = 20) throws -> [PastePilotCLIItem] {
        guard (1...500).contains(limit) else {
            throw PastePilotCLIError.invalidArguments("--limit must be between 1 and 500.")
        }
        let query = ClipboardSearchQuery(rawQuery)
        guard !query.isEmpty else {
            throw PastePilotCLIError.invalidArguments("search requires a query or filter.")
        }

        return try withDatabase { db in
            let textMatchIDs: Set<String>?
            if query.hasSearchTerms {
                do {
                    let matchedUUIDs = try SQLiteHistoryStore.matchingIDs(
                        query: query,
                        db: db
                    )
                    textMatchIDs = Set(matchedUUIDs.map(\.uuidString))
                } catch SQLiteHistoryStore.SQLiteHistoryError.searchUnavailable {
                    textMatchIDs = []
                }
            } else {
                textMatchIDs = nil
            }

            if let textMatchIDs, textMatchIDs.isEmpty {
                return []
            }

            let rows = try loadSearchRows(db: db)
            var results: [PastePilotCLIItem] = []
            results.reserveCapacity(min(limit, rows.count))
            for (offset, row) in rows.enumerated() {
                if let textMatchIDs, !textMatchIDs.contains(row.id) {
                    continue
                }
                guard query.matchesFilters(row.filterItem) else {
                    continue
                }
                results.append(try cliItem(from: row, index: offset + 1))
                if results.count >= limit {
                    break
                }
            }
            return results
        }
    }

    public func read(_ selector: String) throws -> PastePilotCLIItem {
        try withDatabase { db in
            let (row, index) = try loadSelectedRow(selector, db: db)
            return try cliItem(from: row, index: index)
        }
    }

    public func copy(
        _ selector: String,
        to pasteboard: NSPasteboard = .general
    ) throws {
        let payload = try withDatabase { db -> CopyPayload in
            let (row, index) = try loadSelectedRow(selector, db: db)
            let item = try cliItem(from: row, index: index)
            guard !item.isProtected else { throw PastePilotCLIError.protectedItem }
            let representations = try loadPasteboardRepresentations(for: row.id, db: db)
            let richText = try loadRichText(for: row.id, db: db)
            return CopyPayload(
                item: item,
                representations: representations,
                richText: richText
            )
        }

        let item = payload.item
        if copyPasteboardRepresentations(payload.representations, to: pasteboard) {
            return
        }
        if item.kind == "file", !item.filePaths.isEmpty {
            let existingURLs = item.filePaths
                .filter { fileManager.fileExists(atPath: $0) }
                .map { NSURL(fileURLWithPath: $0) }
            guard !existingURLs.isEmpty else {
                throw PastePilotCLIError.unsupportedCopy(item.kind)
            }
            pasteboard.clearContents()
            guard pasteboard.writeObjects(existingURLs) else {
                throw PastePilotCLIError.unsupportedCopy(item.kind)
            }
            return
        }
        if item.kind == "richText",
           let richText = payload.richText,
           copyRichText(richText, plainText: item.content, to: pasteboard) {
            return
        }
        if item.kind == "image", let imagePath = item.imagePath,
           let image = NSImage(contentsOfFile: imagePath) {
            pasteboard.clearContents()
            guard pasteboard.writeObjects([image]) else {
                throw PastePilotCLIError.unsupportedCopy(item.kind)
            }
            return
        }
        if let content = item.content {
            pasteboard.clearContents()
            guard pasteboard.setString(content, forType: .string) else {
                throw PastePilotCLIError.unsupportedCopy(item.kind)
            }
            return
        }
        throw PastePilotCLIError.unsupportedCopy(item.kind)
    }

    public func diagnostics() throws -> PastePilotCLIDiagnostics {
        try withDatabase { db in
            let databaseURL = self.databaseURL
            let schemaVersion = try Int.fetchOne(
                db,
                sql: "SELECT CAST(value AS INTEGER) FROM metadata WHERE key = 'schema_version'"
            )
            let integrityCheck = try String.fetchOne(db, sql: "PRAGMA quick_check") ?? "unknown"
            let itemCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items") ?? 0
            let protectedItemCount = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM items WHERE is_protected = 1"
            ) ?? 0
            let images = assetSummary(in: dataDirectoryURL.appendingPathComponent("images"))
            let text = assetSummary(in: dataDirectoryURL.appendingPathComponent("text"))
            let databaseBytes = fileByteCount(databaseURL)
                + fileByteCount(URL(fileURLWithPath: databaseURL.path + "-wal"))
                + fileByteCount(URL(fileURLWithPath: databaseURL.path + "-shm"))
            return PastePilotCLIDiagnostics(
                dataDirectory: dataDirectoryURL.path,
                database: databaseURL.path,
                schemaVersion: schemaVersion,
                integrityCheck: integrityCheck,
                itemCount: itemCount,
                protectedItemCount: protectedItemCount,
                imageAssetCount: images.count,
                textAssetCount: text.count,
                retainedBytes: databaseBytes + images.bytes + text.bytes
            )
        }
    }

    public func exportBackup(to archiveURL: URL, force: Bool = false) throws {
        let archiveURL = archiveURL.standardizedFileURL
        if fileManager.fileExists(atPath: archiveURL.path) {
            guard force else { throw PastePilotCLIError.destinationExists(archiveURL.path) }
        }
        guard fileManager.fileExists(atPath: databaseURL.path) else {
            throw PastePilotCLIError.databaseMissing(databaseURL.path)
        }

        let service = HistoryBackupService(
            dataDirectoryURL: dataDirectoryURL,
            fileManager: fileManager
        )
        do {
            _ = try service.exportBackup(to: archiveURL) { sourceDatabaseURL, destinationDatabaseURL in
                var sourceConfiguration = Configuration()
                sourceConfiguration.readonly = true
                let source = try DatabaseQueue(
                    path: sourceDatabaseURL.path,
                    configuration: sourceConfiguration
                )
                let destination = try DatabaseQueue(path: destinationDatabaseURL.path)
                try source.backup(to: destination)
            }
        } catch let error as HistoryBackupError {
            throw PastePilotCLIError.archiveFailed(error.localizedDescription)
        }
    }

    private var databaseURL: URL {
        dataDirectoryURL.appendingPathComponent("history.sqlite")
    }

    private func withDatabase<T>(_ body: (Database) throws -> T) throws -> T {
        guard fileManager.fileExists(atPath: databaseURL.path) else {
            throw PastePilotCLIError.databaseMissing(databaseURL.path)
        }
        var configuration = Configuration()
        configuration.readonly = true
        let queue = try DatabaseQueue(path: databaseURL.path, configuration: configuration)
        return try queue.read(body)
    }

    private struct CopyPayload {
        let item: PastePilotCLIItem
        let representations: [ClipboardPasteboardRepresentation]
        let richText: (rtfBase64: String?, html: String?)?
    }

    private struct StoredRow {
        let id: String
        let content: String
        let kind: String
        let createdAt: Date
        let isPinned: Bool
        let containsSensitiveData: Bool
        let isProtected: Bool
        let sourceAppName: String?
        let sourceBundleIdentifier: String?
        let imageFileName: String?
        let contentFileName: String?
        let ocrText: String?
        let userTitle: String?
        let userNote: String?
        let linkMetadataJSON: String?
        let detectedBarcodesJSON: String?
        let tags: [String]
        let filePaths: [String]

        var filterItem: ClipboardItem {
            let linkMetadata: LinkMetadata? = linkMetadataJSON.flatMap {
                try? JSONDecoder().decode(LinkMetadata.self, from: Data($0.utf8))
            }
            let detectedBarcodes: [DetectedBarcode]? = detectedBarcodesJSON.flatMap {
                try? JSONDecoder().decode([DetectedBarcode].self, from: Data($0.utf8))
            }
            return ClipboardItem(
                id: UUID(uuidString: id) ?? UUID(),
                content: content,
                kind: ContentKind(rawValue: kind) ?? .text,
                createdAt: createdAt,
                isPinned: isPinned,
                containsSensitiveData: containsSensitiveData,
                sourceAppName: sourceAppName,
                sourceBundleIdentifier: sourceBundleIdentifier,
                imageFileName: imageFileName,
                linkMetadata: linkMetadata,
                detectedBarcodes: detectedBarcodes,
                filePaths: filePaths.isEmpty ? nil : filePaths,
                contentFileName: contentFileName,
                ocrText: ocrText,
                userTitle: userTitle,
                userNote: userNote,
                tags: tags,
                protectionState: isProtected ? .locked : nil
            )
        }
    }

    private func orderClause(db: Database) throws -> String {
        let hasPinnedOrder = try Row.fetchAll(
            db,
            sql: "PRAGMA table_info(items)"
        ).contains { row in
            row["name"] as String == "pinned_order"
        }
        return hasPinnedOrder
            ? "is_pinned DESC, pinned_order IS NULL, pinned_order, created_at DESC"
            : "is_pinned DESC, created_at DESC"
    }

    private func loadSearchRows(db: Database) throws -> [StoredRow] {
        let tagsByItemID = try loadTagsByItemID(db: db)
        let filePathsByItemID = try loadFilePathsByItemID(db: db)
        let order = try orderClause(db: db)
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT id, content, kind, created_at, is_pinned, contains_sensitive_data,
                    is_protected, source_app_name, source_bundle_identifier,
                    image_file_name, content_file_name, ocr_text, user_title, user_note,
                    link_metadata_json, detected_barcodes_json
                FROM items
                ORDER BY \(order)
                """
        )
        return rows.map { row in
            let id: String = row["id"]
            return storedRow(
                from: row,
                tags: tagsByItemID[id] ?? [],
                filePaths: filePathsByItemID[id] ?? []
            )
        }
    }

    private func loadSelectedRow(
        _ selector: String,
        db: Database
    ) throws -> (StoredRow, Int) {
        let order = try orderClause(db: db)
        let orderedIDs = try String.fetchAll(
            db,
            sql: "SELECT id FROM items ORDER BY \(order)"
        )
        let targetID: String
        let oneBasedIndex: Int
        if let index = Int(selector), index > 0, index <= orderedIDs.count {
            targetID = orderedIDs[index - 1]
            oneBasedIndex = index
        } else {
            let lowerSelector = selector.lowercased()
            let matches = orderedIDs.enumerated().filter {
                $0.element.lowercased().hasPrefix(lowerSelector)
            }
            guard !matches.isEmpty else { throw PastePilotCLIError.itemNotFound(selector) }
            guard matches.count == 1, let match = matches.first else {
                throw PastePilotCLIError.ambiguousItem(selector)
            }
            targetID = match.element
            oneBasedIndex = match.offset + 1
        }

        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT id, content, kind, created_at, is_pinned, contains_sensitive_data,
                    is_protected, source_app_name, source_bundle_identifier,
                    image_file_name, content_file_name, ocr_text, user_title, user_note,
                    link_metadata_json, detected_barcodes_json
                FROM items WHERE id = ?
                """,
            arguments: [targetID]
        ) else {
            throw PastePilotCLIError.itemNotFound(selector)
        }

        let tags = try loadTags(for: targetID, db: db)
        let filePaths = try loadFilePaths(for: targetID, db: db)
        return (storedRow(from: row, tags: tags, filePaths: filePaths), oneBasedIndex)
    }

    private func storedRow(
        from row: Row,
        tags: [String],
        filePaths: [String]
    ) -> StoredRow {
        StoredRow(
            id: row["id"],
            content: row["content"],
            kind: row["kind"],
            createdAt: Date(timeIntervalSince1970: row["created_at"]),
            isPinned: (row["is_pinned"] as Int) != 0,
            containsSensitiveData: (row["contains_sensitive_data"] as Int) != 0,
            isProtected: (row["is_protected"] as Int? ?? 0) != 0,
            sourceAppName: row["source_app_name"],
            sourceBundleIdentifier: row["source_bundle_identifier"],
            imageFileName: row["image_file_name"],
            contentFileName: row["content_file_name"],
            ocrText: row["ocr_text"],
            userTitle: row["user_title"],
            userNote: row["user_note"],
            linkMetadataJSON: row["link_metadata_json"],
            detectedBarcodesJSON: row["detected_barcodes_json"],
            tags: tags,
            filePaths: filePaths
        )
    }

    private func loadTagsByItemID(db: Database) throws -> [String: [String]] {
        let hasTags = try tableExists("item_tags", db: db)
        guard hasTags else { return [:] }
        let tagRows = try Row.fetchAll(
            db,
            sql: """
                SELECT item_id, normalized_name FROM item_tags
                ORDER BY item_id, ordinal
                """
        )
        return Dictionary(grouping: tagRows, by: { $0["item_id"] as String })
            .mapValues { rows in rows.map { $0["normalized_name"] as String } }
    }

    private func loadFilePathsByItemID(db: Database) throws -> [String: [String]] {
        let hasFilePaths = try tableExists("file_paths", db: db)
        guard hasFilePaths else { return [:] }
        let filePathRows = try Row.fetchAll(
            db,
            sql: "SELECT item_id, path FROM file_paths ORDER BY item_id, ordinal"
        )
        return Dictionary(grouping: filePathRows, by: { $0["item_id"] as String })
            .mapValues { rows in rows.map { $0["path"] as String } }
    }

    private func loadTags(for itemID: String, db: Database) throws -> [String] {
        guard try tableExists("item_tags", db: db) else { return [] }
        return try String.fetchAll(
            db,
            sql: """
                SELECT normalized_name FROM item_tags
                WHERE item_id = ?
                ORDER BY ordinal
                """,
            arguments: [itemID]
        )
    }

    private func loadFilePaths(for itemID: String, db: Database) throws -> [String] {
        guard try tableExists("file_paths", db: db) else { return [] }
        return try String.fetchAll(
            db,
            sql: "SELECT path FROM file_paths WHERE item_id = ? ORDER BY ordinal",
            arguments: [itemID]
        )
    }

    private func loadPasteboardRepresentations(
        for itemID: String,
        db: Database
    ) throws -> [ClipboardPasteboardRepresentation] {
        guard try tableExists("pasteboard_representations", db: db) else { return [] }
        return try Row.fetchAll(
            db,
            sql: """
                SELECT item_index, type_identifier, data
                FROM pasteboard_representations
                WHERE item_id = ?
                ORDER BY item_index, ordinal
                """,
            arguments: [itemID]
        ).map { row in
            ClipboardPasteboardRepresentation(
                itemIndex: row["item_index"],
                typeIdentifier: row["type_identifier"],
                data: row["data"]
            )
        }
    }

    private func loadRichText(
        for itemID: String,
        db: Database
    ) throws -> (rtfBase64: String?, html: String?)? {
        guard try tableExists("rich_text", db: db),
              let row = try Row.fetchOne(
                db,
                sql: "SELECT rtf_base64, html FROM rich_text WHERE item_id = ?",
                arguments: [itemID]
              ) else {
            return nil
        }
        let rtfBase64: String? = row["rtf_base64"]
        let html: String? = row["html"]
        guard rtfBase64 != nil || html != nil else { return nil }
        return (rtfBase64: rtfBase64, html: html)
    }

    private func tableExists(_ name: String, db: Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?)",
            arguments: [name]
        ) ?? false
    }

    private func copyPasteboardRepresentations(
        _ representations: [ClipboardPasteboardRepresentation],
        to pasteboard: NSPasteboard
    ) -> Bool {
        guard !representations.isEmpty else { return false }
        let grouped = Dictionary(
            grouping: representations.enumerated(),
            by: { $0.element.itemIndex }
        )
        let pasteboardItems = grouped.keys.sorted().compactMap { itemIndex -> NSPasteboardItem? in
            let pasteboardItem = NSPasteboardItem()
            let didSetAnyType = grouped[itemIndex, default: []]
                .sorted { $0.offset < $1.offset }
                .reduce(false) { didSetSoFar, entry in
                    pasteboardItem.setData(
                        entry.element.data,
                        forType: NSPasteboard.PasteboardType(
                            rawValue: entry.element.typeIdentifier
                        )
                    ) || didSetSoFar
                }
            return didSetAnyType ? pasteboardItem : nil
        }
        guard !pasteboardItems.isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects(pasteboardItems)
    }

    private func copyRichText(
        _ richText: (rtfBase64: String?, html: String?),
        plainText: String?,
        to pasteboard: NSPasteboard
    ) -> Bool {
        let rtfData = richText.rtfBase64.flatMap { Data(base64Encoded: $0) }
        let html = richText.html
        guard rtfData != nil || html != nil else { return false }

        pasteboard.clearContents()
        var wroteRichText = false
        if let rtfData {
            wroteRichText = pasteboard.setData(rtfData, forType: .rtf) || wroteRichText
        }
        if let html {
            wroteRichText = pasteboard.setString(html, forType: .html) || wroteRichText
        }
        if let plainText {
            _ = pasteboard.setString(plainText, forType: .string)
        }
        return wroteRichText
    }

    private func cliItem(from row: StoredRow, index: Int) throws -> PastePilotCLIItem {
        PastePilotCLIItem(
            index: index,
            id: row.id,
            kind: row.kind,
            createdAt: row.createdAt,
            isPinned: row.isPinned,
            isProtected: row.isProtected,
            containsSensitiveData: row.containsSensitiveData,
            sourceAppName: row.isProtected ? nil : row.sourceAppName,
            title: row.userTitle,
            note: row.userNote,
            tags: row.tags,
            content: try effectiveContent(for: row),
            imagePath: try imagePath(for: row),
            filePaths: row.isProtected ? [] : row.filePaths
        )
    }

    private func effectiveContent(for row: StoredRow) throws -> String? {
        guard !row.isProtected else { return nil }
        if let fileName = row.contentFileName {
            return try String(contentsOf: safeAssetURL(fileName, directory: "text"), encoding: .utf8)
        }
        return row.content.isEmpty ? nil : row.content
    }

    private func imagePath(for row: StoredRow) throws -> String? {
        guard !row.isProtected, let fileName = row.imageFileName else { return nil }
        return try safeAssetURL(fileName, directory: "images").path
    }

    private func safeAssetURL(_ fileName: String, directory: String) throws -> URL {
        guard !fileName.isEmpty,
              fileName == URL(fileURLWithPath: fileName).lastPathComponent,
              fileName != ".",
              fileName != ".." else {
            throw PastePilotCLIError.unsafeAssetPath
        }
        return dataDirectoryURL
            .appendingPathComponent(directory, isDirectory: true)
            .appendingPathComponent(fileName)
    }

    private func assetSummary(in directoryURL: URL) -> (count: Int, bytes: Int64) {
        guard let enumerator = fileManager.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        ) else { return (0, 0) }
        var count = 0
        var bytes: Int64 = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true {
                count += 1
                bytes += Int64(values?.fileSize ?? 0)
            }
        }
        return (count, bytes)
    }

    private func fileByteCount(_ url: URL) -> Int64 {
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }
}
