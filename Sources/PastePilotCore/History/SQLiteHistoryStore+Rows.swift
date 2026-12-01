import Foundation
import GRDB

extension SQLiteHistoryStore {
    struct StoredItem {
        let item: ClipboardItem
        let filePaths: [String]
        let richTextRTFBase64: String?
        let richTextHTML: String?
        let pasteboardRepresentations: [ClipboardPasteboardRepresentation]
        let encodedProtectedPayload: Data?
        let protectedPayloadDigest: String?
    }

    private struct LockedRowState: Equatable {
        let isPinned: Bool
        let pinnedOrder: Int?
        let createdAt: TimeInterval
        let userTitle: String?
        let userNote: String?
        let metadataVersion: Int
        let tags: [String]
    }

    func loadItems(
        db: Database,
        includeHeavyPayloads: Bool = true
    ) throws -> [ClipboardItem] {
        try loadItemsWithCache(
            db: db,
            includeHeavyPayloads: includeHeavyPayloads
        ).items
    }

    func loadItemsWithCache(
        db: Database,
        includeHeavyPayloads: Bool = true
    ) throws -> (items: [ClipboardItem], cache: SaveCache) {
        let dataVersion = try Int64.fetchOne(db, sql: "PRAGMA data_version")
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT * FROM items
                ORDER BY is_pinned DESC, pinned_order IS NULL, pinned_order, created_at DESC
                """
        )
        guard !rows.isEmpty else {
            let indexedIDs = try searchIndexItemIDs(db: db)
            return (
                [],
                SaveCache(
                    lastDataVersion: dataVersion,
                    fingerprintsByID: [:],
                    itemsByID: [:],
                    indexedIDs: indexedIDs
                )
            )
        }

        let tagsByItemID = Dictionary(
            grouping: try Row.fetchAll(
                db,
                sql: """
                    SELECT item_id, normalized_name FROM item_tags
                    ORDER BY item_id, ordinal
                    """
            ),
            by: { $0["item_id"] as String }
        ).mapValues { $0.map { $0["normalized_name"] as String } }

        let filePathsByItemID = Dictionary(
            grouping: try Row.fetchAll(
                db,
                sql: """
                    SELECT item_id, path FROM file_paths
                    ORDER BY item_id, ordinal
                    """
            ),
            by: { $0["item_id"] as String }
        ).mapValues { $0.map { $0["path"] as String } }

        let richTextByItemID: [String: (rtfBase64: String?, html: String?)]
        let richTextByteCountsByItemID: [String: (rtfBytes: Int, htmlBytes: Int)]
        let representationsByItemID: [String: [ClipboardPasteboardRepresentation]]
        let representationByteCountsByItemID: [String: Int]

        if includeHeavyPayloads {
            richTextByItemID = Dictionary(
                uniqueKeysWithValues: try Row.fetchAll(
                    db,
                    sql: "SELECT item_id, rtf_base64, html FROM rich_text"
                ).map { row in
                    (
                        row["item_id"] as String,
                        (rtfBase64: row["rtf_base64"] as String?, html: row["html"] as String?)
                    )
                }
            )
            richTextByteCountsByItemID = [:]
            representationsByItemID = Dictionary(
                grouping: try Row.fetchAll(
                    db,
                    sql: """
                        SELECT item_id, item_index, type_identifier, data
                        FROM pasteboard_representations
                        ORDER BY item_id, item_index, ordinal
                        """
                ),
                by: { $0["item_id"] as String }
            ).mapValues { repRows in
                repRows.map { representationRow in
                    ClipboardPasteboardRepresentation(
                        itemIndex: representationRow["item_index"],
                        typeIdentifier: representationRow["type_identifier"],
                        data: representationRow["data"]
                    )
                }
            }
            representationByteCountsByItemID = [:]
        } else {
            richTextByItemID = [:]
            richTextByteCountsByItemID = Dictionary(
                uniqueKeysWithValues: try Row.fetchAll(
                    db,
                    sql: """
                        SELECT item_id,
                            COALESCE(LENGTH(CAST(rtf_base64 AS BLOB)), 0) AS rtf_bytes,
                            COALESCE(LENGTH(CAST(html AS BLOB)), 0) AS html_bytes
                        FROM rich_text
                        """
                ).map { row in
                    (
                        row["item_id"] as String,
                        (rtfBytes: row["rtf_bytes"] as Int, htmlBytes: row["html_bytes"] as Int)
                    )
                }
            )
            representationsByItemID = [:]
            representationByteCountsByItemID = Dictionary(
                uniqueKeysWithValues: try Row.fetchAll(
                    db,
                    sql: """
                        SELECT item_id,
                            SUM(LENGTH(data) + LENGTH(CAST(type_identifier AS BLOB))) AS byte_count
                        FROM pasteboard_representations
                        GROUP BY item_id
                        """
                ).map { row in
                    (row["item_id"] as String, row["byte_count"] as Int)
                }
            )
        }

        var fingerprintsByID: [String: String] = [:]
        fingerprintsByID.reserveCapacity(rows.count)
        var itemsByID: [UUID: ClipboardItem] = [:]
        itemsByID.reserveCapacity(rows.count)

        let items: [ClipboardItem] = try rows.compactMap { row in
            let idString: String = row["id"]
            guard let id = UUID(uuidString: idString) else { return nil }
            fingerprintsByID[idString] = row["fingerprint"]
            let kindRaw: String = row["kind"]
            let kind = ContentKind(rawValue: kindRaw) ?? .text
            let tags = tagsByItemID[idString] ?? []
            let isProtected = (row["is_protected"] as Int? ?? 0) != 0
            if isProtected {
                if let encryptedPayload: Data = row["protected_payload"],
                   let plaintext = try? protectedHistoryVault.decrypt(encryptedPayload),
                   var item = try? Self.jsonDecoder.decode(ClipboardItem.self, from: plaintext) {
                    item.protectionState = .unlocked
                    item.isPinned = (row["is_pinned"] as Int) != 0
                    item.pinnedOrder = row["pinned_order"]
                    item.tags = tags.isEmpty ? nil : tags
                    let metadataVersion = row["protected_metadata_version"] as Int? ?? 0
                    if metadataVersion > 0 {
                        item.userTitle = row["user_title"]
                        item.userNote = row["user_note"]
                    } else {
                        // Schema v6 kept these labels only inside the encrypted
                        // payload. Promote them on the first successful unlock.
                        try db.execute(
                            sql: """
                                UPDATE items SET
                                    user_title = ?, user_note = ?,
                                    protected_metadata_version = 1
                                WHERE id = ?
                                """,
                            arguments: [
                                item.userTitle,
                                item.userNote,
                                idString,
                            ]
                        )
                        try replaceSearchIndexEntry(
                            itemID: id,
                            body: Self.protectedMetadataSearchBody(for: item),
                            db: db
                        )
                    }
                    itemsByID[id] = item
                    return item
                }
                let lockedItem = ClipboardItem(
                    id: id,
                    content: "Protected item".localized,
                    kind: kind,
                    createdAt: Date(timeIntervalSince1970: row["created_at"]),
                    isPinned: (row["is_pinned"] as Int) != 0,
                    pinnedOrder: row["pinned_order"],
                    containsSensitiveData: true,
                    userTitle: row["user_title"],
                    userNote: row["user_note"],
                    tags: tags,
                    protectionState: .locked
                )
                itemsByID[id] = lockedItem
                return lockedItem
            }
            let filePaths = filePathsByItemID[idString] ?? []
            let richText = richTextByItemID[idString]
            let pasteboardRepresentations = representationsByItemID[idString] ?? []
            let richTextCounts = richTextByteCountsByItemID[idString]
            let storedRTFBytes = (richTextCounts?.rtfBytes ?? 0) > 0 ? richTextCounts?.rtfBytes : nil
            let storedHTMLBytes = (richTextCounts?.htmlBytes ?? 0) > 0 ? richTextCounts?.htmlBytes : nil
            let rawRepBytes = representationByteCountsByItemID[idString] ?? 0
            let storedRepBytes = rawRepBytes > 0 ? rawRepBytes : nil

            let item = ClipboardItem(
                id: id,
                content: row["content"],
                kind: kind,
                createdAt: Date(timeIntervalSince1970: row["created_at"]),
                isPinned: (row["is_pinned"] as Int) != 0,
                pinnedOrder: row["pinned_order"],
                containsSensitiveData: (row["contains_sensitive_data"] as Int) != 0,
                sourceAppName: row["source_app_name"],
                sourceBundleIdentifier: row["source_bundle_identifier"],
                imageFileName: row["image_file_name"],
                imageWidth: row["image_width"],
                imageHeight: row["image_height"],
                imageByteCount: row["image_byte_count"],
                imageDigest: row["image_digest"],
                imagePerceptualHash: row["image_perceptual_hash"],
                imageSourceURL: row["image_source_url"],
                imageOriginalPath: row["image_original_path"],
                linkMetadata: Self.decodedJSON(from: row["link_metadata_json"]),
                detectedBarcodes: Self.decodedJSON(
                    from: row["detected_barcodes_json"]
                ),
                filePaths: filePaths.isEmpty ? nil : filePaths,
                richTextRTFBase64: richText?.rtfBase64,
                richTextHTML: richText?.html,
                pasteboardRepresentations: pasteboardRepresentations.isEmpty
                    ? nil
                    : pasteboardRepresentations,
                storedRichTextRTFByteCount: storedRTFBytes,
                storedRichTextHTMLByteCount: storedHTMLBytes,
                storedPasteboardRepresentationsByteCount: storedRepBytes,
                contentFileName: row["content_file_name"],
                contentDigest: row["content_digest"],
                contentCharacterCount: row["content_character_count"],
                contentLineCount: row["content_line_count"],
                contentByteCount: row["content_byte_count"],
                ocrText: row["ocr_text"],
                userTitle: row["user_title"],
                userNote: row["user_note"],
                tags: tags
            )
            itemsByID[id] = item
            return item
        }
        let indexedIDs = try searchIndexItemIDs(db: db)
        let cache = SaveCache(
            lastDataVersion: dataVersion,
            fingerprintsByID: fingerprintsByID,
            itemsByID: itemsByID,
            indexedIDs: indexedIDs
        )
        return (items, cache)
    }

    func richText(for itemID: UUID) throws -> (rtfBase64: String?, html: String?)? {
        let dbPool = try databasePool()
        return try dbPool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT rtf_base64, html FROM rich_text WHERE item_id = ?",
                arguments: [itemID.uuidString]
            ) else {
                return nil
            }
            let rtfBase64: String? = row["rtf_base64"]
            let html: String? = row["html"]
            guard rtfBase64 != nil || html != nil else { return nil }
            return (rtfBase64: rtfBase64, html: html)
        }
    }

    func pasteboardRepresentations(
        for itemID: UUID
    ) throws -> [ClipboardPasteboardRepresentation] {
        let dbPool = try databasePool()
        return try dbPool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT item_index, type_identifier, data
                    FROM pasteboard_representations
                    WHERE item_id = ?
                    ORDER BY item_index, ordinal
                    """,
                arguments: [itemID.uuidString]
            ).map { row in
                ClipboardPasteboardRepresentation(
                    itemIndex: row["item_index"],
                    typeIdentifier: row["type_identifier"],
                    data: row["data"]
                )
            }
        }
    }

    func save(_ items: [ClipboardItem], db: Database) throws {
        _ = try save(items, db: db, cache: SaveCache())
    }

    @discardableResult
    func save(
        _ items: [ClipboardItem],
        db: Database,
        cache: SaveCache
    ) throws -> SaveCache {
        let currentDataVersion = try Int64.fetchOne(db, sql: "PRAGMA data_version")
        let canUseCache = cache.lastDataVersion != nil
            && cache.lastDataVersion == currentDataVersion
        var existingFingerprints: [String: String]
        var indexedIDs: Set<String>?
        let cachedItemsByID: [UUID: ClipboardItem]

        if canUseCache {
            existingFingerprints = cache.fingerprintsByID
            indexedIDs = cache.indexedIDs
            cachedItemsByID = cache.itemsByID
        } else {
            existingFingerprints = try Dictionary(
                uniqueKeysWithValues: Row.fetchAll(
                    db,
                    sql: "SELECT id, fingerprint FROM items"
                ).map { row in
                    (row["id"] as String, row["fingerprint"] as String)
                }
            )
            indexedIDs = try searchIndexItemIDs(db: db)
            cachedItemsByID = [:]
        }

        let snapshotIDs = Set(items.map { $0.id.uuidString })
        let staleIDs = Set(existingFingerprints.keys).subtracting(snapshotIDs)
        try deleteStaleItems(
            staleIDs: staleIDs,
            hasSearchIndex: indexedIDs != nil,
            db: db
        )
        for staleID in staleIDs {
            existingFingerprints.removeValue(forKey: staleID)
            indexedIDs?.remove(staleID)
        }

        var nextFingerprints = existingFingerprints
        var nextItemsByID: [UUID: ClipboardItem] = [:]
        nextItemsByID.reserveCapacity(items.count)
        var nextIndexedIDs = indexedIDs
        var itemsToProcess: [ClipboardItem] = []

        for item in items {
            let itemID = item.id.uuidString
            if let previous = cachedItemsByID[item.id],
               previous == item,
               existingFingerprints[itemID] != nil,
               indexedIDs?.contains(itemID) ?? true {
                nextItemsByID[item.id] = item
                continue
            }
            itemsToProcess.append(item)
        }

        guard !itemsToProcess.isEmpty else {
            return SaveCache(
                lastDataVersion: currentDataVersion,
                fingerprintsByID: nextFingerprints,
                itemsByID: nextItemsByID,
                indexedIDs: nextIndexedIDs
            )
        }

        let storedItems = try itemsToProcess.map { item in
            let encodedProtectedPayload: Data?
            let protectedPayloadDigest: String?
            if item.protectionState == .unlocked {
                let encodedItem = try Self.encodedProtectedPayload(item)
                encodedProtectedPayload = encodedItem
                protectedPayloadDigest = ContentDigest.sha256Hex(for: encodedItem)
            } else {
                encodedProtectedPayload = nil
                protectedPayloadDigest = nil
            }
            return StoredItem(
                item: item,
                filePaths: item.isProtected ? [] : item.filePaths ?? [],
                richTextRTFBase64: item.isProtected ? nil : item.richTextRTFBase64,
                richTextHTML: item.isProtected ? nil : item.richTextHTML,
                pasteboardRepresentations: item.isProtected
                    ? []
                    : item.pasteboardRepresentations ?? [],
                encodedProtectedPayload: encodedProtectedPayload,
                protectedPayloadDigest: protectedPayloadDigest
            )
        }

        let hasLockedItems = storedItems.contains { $0.item.protectionState == .locked }
        let existingLockedStates: [String: LockedRowState]
        if hasLockedItems {
            let lockedTagsByID = Dictionary(
                grouping: try Row.fetchAll(
                    db,
                    sql: """
                        SELECT item_id, normalized_name FROM item_tags
                        WHERE item_id IN (SELECT id FROM items WHERE is_protected = 1)
                        ORDER BY item_id, ordinal
                        """
                ),
                by: { $0["item_id"] as String }
            ).mapValues { $0.map { $0["normalized_name"] as String } }

            existingLockedStates = try Dictionary(
                uniqueKeysWithValues: Row.fetchAll(
                    db,
                    sql: """
                        SELECT id, is_pinned, pinned_order, created_at, user_title,
                            user_note, protected_metadata_version
                        FROM items WHERE is_protected = 1
                        """
                ).map { row in
                    let id: String = row["id"]
                    return (
                        id,
                        LockedRowState(
                            isPinned: (row["is_pinned"] as Int) != 0,
                            pinnedOrder: row["pinned_order"],
                            createdAt: row["created_at"],
                            userTitle: row["user_title"],
                            userNote: row["user_note"],
                            metadataVersion: row["protected_metadata_version"] as Int? ?? 0,
                            tags: lockedTagsByID[id] ?? []
                        )
                    )
                }
            )
        } else {
            existingLockedStates = [:]
        }

        for storedItem in storedItems {
            let item = storedItem.item
            let itemID = item.id.uuidString
            nextItemsByID[item.id] = item
            if item.protectionState == .locked {
                let existingState = existingLockedStates[itemID]
                let existingMetadataVersion = existingState?.metadataVersion ?? 0
                let metadataVersion = existingMetadataVersion > 0 || item.hasUserMetadata
                    ? 1
                    : 0
                let desiredState = LockedRowState(
                    isPinned: item.isPinned,
                    pinnedOrder: item.pinnedOrder,
                    createdAt: item.createdAt.timeIntervalSince1970,
                    userTitle: item.userTitle,
                    userNote: item.userNote,
                    metadataVersion: metadataVersion,
                    tags: item.tags ?? []
                )
                let needsSearchRefresh = nextIndexedIDs.map { !$0.contains(itemID) } ?? false
                if existingState != desiredState {
                    try db.execute(
                        sql: """
                            UPDATE items SET
                                is_pinned = ?, pinned_order = ?, created_at = ?, user_title = ?,
                                user_note = ?, protected_metadata_version = ?
                            WHERE id = ?
                            """,
                        arguments: [
                            item.isPinned ? 1 : 0,
                            item.pinnedOrder,
                            item.createdAt.timeIntervalSince1970,
                            item.userTitle,
                            item.userNote,
                            metadataVersion,
                            itemID,
                        ]
                    )
                    try replaceTags(for: item, db: db)
                    try refreshSearchIndex(for: storedItem, db: db)
                    nextIndexedIDs?.insert(itemID)
                } else if needsSearchRefresh {
                    try refreshSearchIndex(for: storedItem, db: db)
                    nextIndexedIDs?.insert(itemID)
                }
                continue
            }
            let fingerprint = Self.fingerprint(for: storedItem)
            let needsItemRefresh = existingFingerprints[itemID] != fingerprint
            let needsSearchRefresh = nextIndexedIDs.map { !$0.contains(itemID) } ?? false
            guard needsItemRefresh || needsSearchRefresh else {
                continue
            }
            if needsItemRefresh {
                let encryptedPayload = try storedItem.encodedProtectedPayload.map {
                    try protectedHistoryVault.encrypt($0)
                }
                try upsert(
                    storedItem,
                    fingerprint: fingerprint,
                    encryptedProtectedPayload: encryptedPayload,
                    db: db
                )
                try refreshChildren(for: storedItem, db: db)
                nextFingerprints[itemID] = fingerprint
            }
            try refreshSearchIndex(for: storedItem, db: db)
            nextIndexedIDs?.insert(itemID)
        }

        return SaveCache(
            lastDataVersion: currentDataVersion,
            fingerprintsByID: nextFingerprints,
            itemsByID: nextItemsByID,
            indexedIDs: nextIndexedIDs
        )
    }

    func deleteStaleItems(
        staleIDs: Set<String>,
        hasSearchIndex: Bool,
        db: Database
    ) throws {
        guard !staleIDs.isEmpty else { return }
        let chunkSize = 500
        let allIDs = Array(staleIDs)
        for start in stride(from: 0, to: allIDs.count, by: chunkSize) {
            let chunk = Array(allIDs[start..<min(start + chunkSize, allIDs.count)])
            let placeholders = Self.placeholders(count: chunk.count)
            let arguments = StatementArguments(chunk)
            if hasSearchIndex {
                try db.execute(
                    sql: "DELETE FROM search_index WHERE item_id IN (\(placeholders))",
                    arguments: arguments
                )
            }
            try db.execute(
                sql: "DELETE FROM items WHERE id IN (\(placeholders))",
                arguments: arguments
            )
        }
    }

    func upsert(
        _ storedItem: StoredItem,
        fingerprint: String,
        encryptedProtectedPayload: Data?,
        db: Database
    ) throws {
        let item = storedItem.item
        let protected = item.isProtected
        try db.execute(
            sql: """
                INSERT INTO items (
                    id, fingerprint, content, kind, created_at, is_pinned, pinned_order,
                    contains_sensitive_data, source_app_name,
                    source_bundle_identifier, image_file_name, image_width,
                    image_height, image_byte_count, image_digest,
                    image_perceptual_hash,
                    image_source_url, image_original_path, link_metadata_json,
                    detected_barcodes_json, content_file_name,
                    content_digest, content_character_count,
                    content_line_count, content_byte_count, ocr_text,
                    user_title, user_note,
                    is_protected, protected_payload, protected_metadata_version
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    fingerprint = excluded.fingerprint,
                    content = excluded.content,
                    kind = excluded.kind,
                    created_at = excluded.created_at,
                    is_pinned = excluded.is_pinned,
                    pinned_order = excluded.pinned_order,
                    contains_sensitive_data = excluded.contains_sensitive_data,
                    source_app_name = excluded.source_app_name,
                    source_bundle_identifier = excluded.source_bundle_identifier,
                    image_file_name = excluded.image_file_name,
                    image_width = excluded.image_width,
                    image_height = excluded.image_height,
                    image_byte_count = excluded.image_byte_count,
                    image_digest = excluded.image_digest,
                    image_perceptual_hash = excluded.image_perceptual_hash,
                    image_source_url = excluded.image_source_url,
                    image_original_path = excluded.image_original_path,
                    link_metadata_json = excluded.link_metadata_json,
                    detected_barcodes_json = excluded.detected_barcodes_json,
                    content_file_name = excluded.content_file_name,
                    content_digest = excluded.content_digest,
                    content_character_count = excluded.content_character_count,
                    content_line_count = excluded.content_line_count,
                    content_byte_count = excluded.content_byte_count,
                    ocr_text = excluded.ocr_text,
                    user_title = excluded.user_title,
                    user_note = excluded.user_note,
                    is_protected = excluded.is_protected,
                    protected_payload = excluded.protected_payload,
                    protected_metadata_version = excluded.protected_metadata_version
                """,
            arguments: [
                item.id.uuidString,
                fingerprint,
                protected ? "" : item.content,
                item.kind.rawValue,
                item.createdAt.timeIntervalSince1970,
                item.isPinned ? 1 : 0,
                item.pinnedOrder,
                protected ? 1 : (item.containsSensitiveData ? 1 : 0),
                protected ? nil : item.sourceAppName,
                protected ? nil : item.sourceBundleIdentifier,
                protected ? nil : item.imageFileName,
                protected ? nil : item.imageWidth,
                protected ? nil : item.imageHeight,
                protected ? nil : item.imageByteCount,
                protected ? nil : item.imageDigest,
                protected ? nil : item.imagePerceptualHash,
                protected ? nil : item.imageSourceURL,
                protected ? nil : item.imageOriginalPath,
                protected ? nil : Self.encodedJSON(item.linkMetadata),
                protected ? nil : Self.encodedJSON(item.detectedBarcodes),
                protected ? nil : item.contentFileName,
                protected ? nil : item.contentDigest,
                protected ? nil : item.contentCharacterCount,
                protected ? nil : item.contentLineCount,
                protected ? nil : item.contentByteCount,
                protected ? nil : item.ocrText,
                item.userTitle,
                item.userNote,
                protected ? 1 : 0,
                encryptedProtectedPayload,
                protected ? 1 : 0
            ]
        )
    }

    func refreshChildren(
        for storedItem: StoredItem,
        db: Database
    ) throws {
        let item = storedItem.item
        let id = item.id.uuidString
        if !item.hasDeferredRichText || item.isProtected {
            try db.execute(
                sql: "DELETE FROM rich_text WHERE item_id = ?",
                arguments: [id]
            )
            if storedItem.richTextRTFBase64 != nil || storedItem.richTextHTML != nil {
                try db.execute(
                    sql: """
                        INSERT INTO rich_text (item_id, rtf_base64, html)
                        VALUES (?, ?, ?)
                        """,
                    arguments: [
                        id,
                        storedItem.richTextRTFBase64,
                        storedItem.richTextHTML
                    ]
                )
            }
        }

        try db.execute(
            sql: "DELETE FROM file_paths WHERE item_id = ?",
            arguments: [id]
        )
        for (index, path) in storedItem.filePaths.enumerated() {
            try db.execute(
                sql: """
                    INSERT INTO file_paths (item_id, ordinal, path)
                    VALUES (?, ?, ?)
                    """,
                arguments: [id, index, path]
            )
        }

        if !item.hasDeferredPasteboardRepresentations || item.isProtected {
            try db.execute(
                sql: "DELETE FROM pasteboard_representations WHERE item_id = ?",
                arguments: [id]
            )
            for (index, representation) in storedItem.pasteboardRepresentations.enumerated() {
                try db.execute(
                    sql: """
                        INSERT INTO pasteboard_representations (
                            item_id, item_index, ordinal, type_identifier, data
                        )
                        VALUES (?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        id,
                        representation.itemIndex,
                        index,
                        representation.typeIdentifier,
                        representation.data
                    ]
                )
            }
        }

        try replaceTags(for: item, db: db)
    }

    func tags(for id: UUID, db: Database) throws -> [String] {
        try String.fetchAll(
            db,
            sql: """
                SELECT normalized_name FROM item_tags
                WHERE item_id = ?
                ORDER BY ordinal
                """,
            arguments: [id.uuidString]
        )
    }


    func replaceTags(for item: ClipboardItem, db: Database) throws {
        let id = item.id.uuidString
        try db.execute(sql: "DELETE FROM item_tags WHERE item_id = ?", arguments: [id])
        for (index, tag) in (item.tags ?? []).enumerated() {
            try db.execute(
                sql: """
                    INSERT INTO item_tags (item_id, ordinal, normalized_name)
                    VALUES (?, ?, ?)
                    """,
                arguments: [id, index, tag]
            )
        }
    }


    static func fingerprint(for storedItem: StoredItem) -> String {
        let item = storedItem.item
        if item.isProtected {
            return ContentDigest.sha256Hex(
                for: [
                    item.id.uuidString,
                    item.kind.rawValue,
                    item.isPinned ? "1" : "0",
                    item.pinnedOrder.map(String.init) ?? "",
                    storedItem.protectedPayloadDigest ?? "locked",
                ].joined(separator: "\u{1E}")
            )
        }
        var parts: [String] = []
        parts.reserveCapacity(24 + storedItem.pasteboardRepresentations.count * 3)
        parts.append(item.id.uuidString)
        parts.append(item.content)
        parts.append(item.kind.rawValue)
        parts.append(String(item.createdAt.timeIntervalSince1970))
        parts.append(item.isPinned ? "1" : "0")
        parts.append(item.pinnedOrder.map(String.init) ?? "")
        parts.append(item.containsSensitiveData ? "1" : "0")
        parts.append(item.sourceAppName ?? "")
        parts.append(item.sourceBundleIdentifier ?? "")
        parts.append(item.imageFileName ?? "")
        parts.append(item.imageWidth.map(String.init) ?? "")
        parts.append(item.imageHeight.map(String.init) ?? "")
        parts.append(item.imageByteCount.map(String.init) ?? "")
        parts.append(item.imageDigest ?? "")
        parts.append(item.imagePerceptualHash ?? "")
        parts.append(item.imageSourceURL ?? "")
        parts.append(item.imageOriginalPath ?? "")
        parts.append(Self.encodedJSON(item.linkMetadata) ?? "")
        parts.append(Self.encodedJSON(item.detectedBarcodes) ?? "")
        parts.append(storedItem.filePaths.joined(separator: "\u{1F}"))
        if item.hasDeferredRichText {
            parts.append("deferred-rtf:\(item.storedRichTextRTFByteCount ?? 0)")
            parts.append("deferred-html:\(item.storedRichTextHTMLByteCount ?? 0)")
        } else {
            parts.append(storedItem.richTextRTFBase64 ?? "")
            parts.append(storedItem.richTextHTML ?? "")
        }
        if item.hasDeferredPasteboardRepresentations {
            parts.append("deferred-reps:\(item.storedPasteboardRepresentationsByteCount ?? 0)")
        } else {
            for representation in storedItem.pasteboardRepresentations {
                parts.append(String(representation.itemIndex))
                parts.append(representation.typeIdentifier)
                parts.append(ContentDigest.sha256Hex(for: representation.data))
            }
        }
        parts.append(item.contentFileName ?? "")
        parts.append(item.contentDigest ?? "")
        parts.append(item.contentCharacterCount.map(String.init) ?? "")
        parts.append(item.contentLineCount.map(String.init) ?? "")
        parts.append(item.contentByteCount.map(String.init) ?? "")
        parts.append(item.ocrText ?? "")
        parts.append(item.userTitle ?? "")
        parts.append(item.userNote ?? "")
        parts.append(item.tags?.joined(separator: "\u{1F}") ?? "")
        return ContentDigest.sha256Hex(for: parts.joined(separator: "\u{1E}"))
    }

    private static let jsonDecoder = JSONDecoder()
    private static let jsonEncoder = JSONEncoder()
    private static let sortedJSONEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    static func encodedProtectedPayload(_ item: ClipboardItem) throws -> Data {
        try sortedJSONEncoder.encode(item)
    }

    static func decodedJSON<Value: Decodable>(from json: String?) -> Value? {
        guard let json,
              let data = json.data(using: .utf8) else {
            return nil
        }
        return try? jsonDecoder.decode(Value.self, from: data)
    }

    static func encodedJSON<Value: Encodable>(_ value: Value?) -> String? {
        guard let value,
              let data = try? jsonEncoder.encode(value) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
