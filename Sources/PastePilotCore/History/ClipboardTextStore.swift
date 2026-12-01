import Foundation

public struct ClipboardTextStore: Sendable {
    public static let externalizationByteLimit = 64 * 1_024
    private static let searchChunkByteLimit = 64 * 1_024

    public let directoryURL: URL

    public init(directoryURL: URL) {
        self.directoryURL = directoryURL
    }

    public func content(fileName: String) -> String? {
        try? String(contentsOf: url(fileName: fileName), encoding: .utf8)
    }

    public func content(
        fileName: String,
        contains query: String,
        isCancelled: () -> Bool = { false }
    ) -> Bool {
        content(
            fileName: fileName,
            matching: ClipboardSearchQuery(query),
            isCancelled: isCancelled
        )
    }

    public func content(
        fileName: String,
        matching query: ClipboardSearchQuery,
        isCancelled: () -> Bool = { false }
    ) -> Bool {
        guard query.hasSearchTerms,
              !isCancelled(),
              let handle = try? FileHandle(forReadingFrom: url(fileName: fileName)) else {
            return false
        }
        defer { try? handle.close() }

        let longestTermByteCount = query.terms.map(\.utf8.count).max() ?? 0
        let overlapByteLimit = max(longestTermByteCount * 4, 16)
        var unmatchedTerms = Set(query.terms)
        var overlap = Data()

        while true {
            guard !isCancelled() else { return false }
            let chunk = handle.readData(ofLength: Self.searchChunkByteLimit)
            guard !chunk.isEmpty else { return false }

            var searchableData = Data()
            searchableData.reserveCapacity(overlap.count + chunk.count)
            searchableData.append(overlap)
            searchableData.append(chunk)

            let searchableText = String(decoding: searchableData, as: UTF8.self)
            for term in Array(unmatchedTerms)
                where searchableText.localizedCaseInsensitiveContains(term) {
                unmatchedTerms.remove(term)
            }
            if unmatchedTerms.isEmpty {
                return true
            }

            if searchableData.count > overlapByteLimit {
                overlap = searchableData.suffix(overlapByteLimit)
            } else {
                overlap = searchableData
            }
        }
    }

    public func prefix(fileName: String, maxCharacters: Int) -> String? {
        guard maxCharacters > 0 else { return "" }
        let url = url(fileName: fileName)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        let byteLimit = maxCharacters * 4 + 4
        let data = handle.readData(ofLength: byteLimit)
        let decoded = String(decoding: data, as: UTF8.self)
        return TextClipping.clippedText(
            from: decoded,
            maxCharacters: maxCharacters
        ).text
    }

    public func byteCount(fileName: String) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(
            atPath: url(fileName: fileName).path
        )
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    public func save(_ content: String, fileName: String) throws {
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        try content.write(
            to: url(fileName: fileName),
            atomically: true,
            encoding: .utf8
        )
    }

    public func delete(fileName: String) {
        try? FileManager.default.removeItem(at: url(fileName: fileName))
    }

    public func removeOrphans(retaining fileNames: Set<String>) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil
        ) else {
            return
        }
        for file in files where !fileNames.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func url(fileName: String) -> URL {
        directoryURL.appendingPathComponent(fileName)
    }
}

public enum ClipboardFullTextSearch {
    public static func matchingIDs(
        query: String,
        targets: [(id: UUID, fileName: String)],
        textDirectoryURL: URL,
        isCancelled: () -> Bool = { false }
    ) -> Set<UUID> {
        let searchQuery = ClipboardSearchQuery(query)
        guard searchQuery.hasSearchTerms, !targets.isEmpty else { return [] }
        let textStore = ClipboardTextStore(directoryURL: textDirectoryURL)
        var ids = Set<UUID>()

        for target in targets {
            guard !isCancelled() else { return ids }
            if textStore.content(
                fileName: target.fileName,
                matching: searchQuery,
                isCancelled: isCancelled
            ) {
                ids.insert(target.id)
            }
        }

        return ids
    }
}

public struct ProcessedClipboardText: Sendable {
    public let content: String
    public let fileName: String?
    public let characterCount: Int
    public let lineCount: Int
    public let byteCount: Int
    public let digest: String
    public let externalizationFailed: Bool

    public init(
        content: String,
        fileName: String?,
        characterCount: Int,
        lineCount: Int,
        byteCount: Int,
        digest: String,
        externalizationFailed: Bool
    ) {
        self.content = content
        self.fileName = fileName
        self.characterCount = characterCount
        self.lineCount = lineCount
        self.byteCount = byteCount
        self.digest = digest
        self.externalizationFailed = externalizationFailed
    }
}

public final class ClipboardTextWriteQueue: Sendable {
    private let queue = DispatchQueue(
        label: "PastePilot.TextWriteQueue",
        qos: .userInitiated
    )

    public init() {}

    public func processAndSave(
        _ content: String,
        id: UUID,
        textStore: ClipboardTextStore,
        logger: any PastePilotLogging = NSLogPastePilotLogger(),
        completion: @escaping @Sendable (ProcessedClipboardText) -> Void
    ) {
        queue.async {
            completion(Self.process(
                content,
                id: id,
                textStore: textStore,
                logger: logger
            ))
        }
    }

    public static func process(
        _ content: String,
        id: UUID,
        textStore: ClipboardTextStore,
        logger: any PastePilotLogging = NSLogPastePilotLogger()
    ) -> ProcessedClipboardText {
        let characterCount = content.count
        let lineCount = content.reduce(1) { count, character in
            character.isNewline ? count + 1 : count
        }
        let byteCount = content.utf8.count
        let digest = ContentDigest.sha256Hex(for: content)
        guard byteCount > ClipboardTextStore.externalizationByteLimit else {
            return ProcessedClipboardText(
                content: content,
                fileName: nil,
                characterCount: characterCount,
                lineCount: lineCount,
                byteCount: byteCount,
                digest: digest,
                externalizationFailed: false
            )
        }

        let fileName = "\(id.uuidString).txt"
        do {
            try textStore.save(content, fileName: fileName)
            return ProcessedClipboardText(
                content: TextClipping.clippedText(
                    from: content,
                    maxCharacters: TextClipping.initialDetailCharacterLimit
                ).text,
                fileName: fileName,
                characterCount: characterCount,
                lineCount: lineCount,
                byteCount: byteCount,
                digest: digest,
                externalizationFailed: false
            )
        } catch {
            logger.log("PastePilot failed to externalize text content: \(error)")
            return ProcessedClipboardText(
                content: content,
                fileName: nil,
                characterCount: characterCount,
                lineCount: lineCount,
                byteCount: byteCount,
                digest: digest,
                externalizationFailed: true
            )
        }
    }
}
