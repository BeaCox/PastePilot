import Foundation

public enum ContentKind: String, Codable, CaseIterable, Sendable {
    case file
    case richText
    case image
    case json
    case url
    case color
    case command
    case error
    case markdown
    case code
    case text

    public var symbol: String {
        switch self {
        case .file: "doc.on.doc"
        case .richText: "textformat"
        case .image: "photo"
        case .json: "curlybraces"
        case .url: "link"
        case .color: "paintpalette"
        case .command: "terminal"
        case .error: "exclamationmark.triangle"
        case .markdown: "text.badge.checkmark"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .text: "doc.text"
        }
    }

    public var localizedTitle: String {
        switch self {
        case .file: "Files".localized
        case .richText: "Rich Text".localized
        case .image: "Image".localized
        case .json: "JSON Data".localized
        case .url: "URL".localized
        case .color: "Color".localized
        case .command: "Command".localized
        case .error: "Error".localized
        case .markdown: "Markdown".localized
        case .code: "Code".localized
        case .text: "Plain Text".localized
        }
    }
}

public enum ClipboardProtectionState: String, Codable, Sendable {
    case unlocked
    case locked
}

public struct ClipboardItem: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let content: String
    public let kind: ContentKind
    public let createdAt: Date
    public var isPinned: Bool
    public var pinnedOrder: Int?
    public var containsSensitiveData: Bool
    public let sourceAppName: String?
    public let sourceBundleIdentifier: String?
    public let imageFileName: String?
    public let imageWidth: Int?
    public let imageHeight: Int?
    public let imageByteCount: Int?
    public let imageDigest: String?
    public let imagePerceptualHash: String?
    public let imageSourceURL: String?
    public let imageOriginalPath: String?
    public var linkMetadata: LinkMetadata?
    public var detectedBarcodes: [DetectedBarcode]?
    public let filePaths: [String]?
    public let richTextRTFBase64: String?
    public let richTextHTML: String?
    public let pasteboardRepresentations: [ClipboardPasteboardRepresentation]?
    public var storedRichTextRTFByteCount: Int? = nil
    public var storedRichTextHTMLByteCount: Int? = nil
    public var storedPasteboardRepresentationsByteCount: Int? = nil
    public let contentFileName: String?
    public let contentDigest: String?
    public let contentCharacterCount: Int?
    public let contentLineCount: Int?
    public let contentByteCount: Int?
    public var ocrText: String?
    public var userTitle: String?
    public var userNote: String?
    public var tags: [String]?
    public var protectionState: ClipboardProtectionState?

    private enum CodingKeys: String, CodingKey {
        case id
        case content
        case kind
        case createdAt
        case isPinned
        case pinnedOrder
        case containsSensitiveData
        case sourceAppName
        case sourceBundleIdentifier
        case imageFileName
        case imageWidth
        case imageHeight
        case imageByteCount
        case imageDigest
        case imagePerceptualHash
        case imageSourceURL
        case imageOriginalPath
        case linkMetadata
        case detectedBarcodes
        case filePaths
        case richTextRTFBase64
        case richTextHTML
        case pasteboardRepresentations
        case contentFileName
        case contentDigest
        case contentCharacterCount
        case contentLineCount
        case contentByteCount
        case ocrText
        case userTitle
        case userNote
        case tags
        case protectionState
    }

    public init(
        id: UUID = UUID(),
        content: String,
        kind: ContentKind,
        createdAt: Date = Date(),
        isPinned: Bool = false,
        pinnedOrder: Int? = nil,
        containsSensitiveData: Bool = false,
        sourceAppName: String? = nil,
        sourceBundleIdentifier: String? = nil,
        imageFileName: String? = nil,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil,
        imageByteCount: Int? = nil,
        imageDigest: String? = nil,
        imagePerceptualHash: String? = nil,
        imageSourceURL: String? = nil,
        imageOriginalPath: String? = nil,
        linkMetadata: LinkMetadata? = nil,
        detectedBarcodes: [DetectedBarcode]? = nil,
        filePaths: [String]? = nil,
        richTextRTFBase64: String? = nil,
        richTextHTML: String? = nil,
        pasteboardRepresentations: [ClipboardPasteboardRepresentation]? = nil,
        storedRichTextRTFByteCount: Int? = nil,
        storedRichTextHTMLByteCount: Int? = nil,
        storedPasteboardRepresentationsByteCount: Int? = nil,
        contentFileName: String? = nil,
        contentDigest: String? = nil,
        contentCharacterCount: Int? = nil,
        contentLineCount: Int? = nil,
        contentByteCount: Int? = nil,
        ocrText: String? = nil,
        userTitle: String? = nil,
        userNote: String? = nil,
        tags: [String]? = nil,
        protectionState: ClipboardProtectionState? = nil
    ) {
        self.id = id
        self.content = content
        self.kind = kind
        self.createdAt = createdAt
        self.isPinned = isPinned
        self.pinnedOrder = isPinned ? pinnedOrder : nil
        self.containsSensitiveData = containsSensitiveData
        self.sourceAppName = sourceAppName
        self.sourceBundleIdentifier = sourceBundleIdentifier
        self.imageFileName = imageFileName
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.imageByteCount = imageByteCount
        self.imageDigest = imageDigest
        self.imagePerceptualHash = imagePerceptualHash
        self.imageSourceURL = imageSourceURL
        self.imageOriginalPath = imageOriginalPath
        self.linkMetadata = linkMetadata
        self.detectedBarcodes = detectedBarcodes?.isEmpty == true ? nil : detectedBarcodes
        self.filePaths = filePaths
        self.richTextRTFBase64 = richTextRTFBase64
        self.richTextHTML = richTextHTML
        self.pasteboardRepresentations = pasteboardRepresentations?.isEmpty == true
            ? nil
            : pasteboardRepresentations
        self.storedRichTextRTFByteCount = storedRichTextRTFByteCount
        self.storedRichTextHTMLByteCount = storedRichTextHTMLByteCount
        self.storedPasteboardRepresentationsByteCount = storedPasteboardRepresentationsByteCount
        self.contentFileName = contentFileName
        self.contentDigest = contentDigest
        self.contentCharacterCount = contentCharacterCount
        self.contentLineCount = contentLineCount
        self.contentByteCount = contentByteCount
        self.ocrText = ocrText
        self.userTitle = Self.normalizedMetadataText(userTitle)
        self.userNote = Self.normalizedMetadataText(userNote)
        self.tags = Self.normalizedTags(tags)
        self.protectionState = protectionState
    }

    public var isImage: Bool {
        kind == .image && imageFileName != nil
    }

    public var fileURLs: [URL] {
        (filePaths ?? []).map { URL(fileURLWithPath: $0) }
    }

    public var hasDeferredRichText: Bool {
        richTextRTFBase64 == nil
            && richTextHTML == nil
            && ((storedRichTextRTFByteCount ?? 0) > 0 || (storedRichTextHTMLByteCount ?? 0) > 0)
    }

    public var hasDeferredPasteboardRepresentations: Bool {
        pasteboardRepresentations == nil && (storedPasteboardRepresentationsByteCount ?? 0) > 0
    }

    public var hasRichText: Bool {
        richTextRTFBase64 != nil || richTextHTML != nil || hasDeferredRichText
    }

    public var hasRichTextHTML: Bool {
        richTextHTML != nil || (storedRichTextHTMLByteCount ?? 0) > 0
    }

    public var hasPasteboardRepresentations: Bool {
        pasteboardRepresentations?.isEmpty == false || hasDeferredPasteboardRepresentations
    }

    public var hasExternalContent: Bool {
        contentFileName != nil
    }

    public var hasUserTitle: Bool {
        userTitle?.isEmpty == false
    }

    public var hasUserNote: Bool {
        userNote?.isEmpty == false
    }

    public var hasTags: Bool {
        tags?.isEmpty == false
    }

    public var hasUserMetadata: Bool {
        hasUserTitle || hasUserNote
    }

    public var hasVisibleMetadata: Bool {
        hasUserMetadata || hasTags
    }

    public var hasDetectedBarcodes: Bool {
        detectedBarcodes?.isEmpty == false
    }

    public var isProtected: Bool {
        protectionState != nil
    }

    public var isProtectedContentAvailable: Bool {
        protectionState == .unlocked
    }

    public var requiresSensitiveContentReveal: Bool {
        containsSensitiveData && !isProtected
    }

    public mutating func updateUserMetadata(
        title: String?,
        note: String?,
        tags: [String]?
    ) {
        userTitle = Self.normalizedMetadataText(title)
        userNote = Self.normalizedMetadataText(note)
        self.tags = Self.normalizedTags(tags)
    }

    public mutating func inheritUserMetadata(from item: ClipboardItem?) {
        guard let item else { return }
        userTitle = item.userTitle
        userNote = item.userNote
        tags = item.tags
    }

    public mutating func inheritEnrichment(from item: ClipboardItem?) {
        guard let item else { return }
        linkMetadata = item.linkMetadata
        detectedBarcodes = item.detectedBarcodes
    }

    private static func normalizedMetadataText(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func normalizedTags(_ tags: [String]?) -> [String]? {
        guard let tags else { return nil }
        var seen = Set<String>()
        let normalized = tags.compactMap { tag -> String? in
            let value = tag
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !value.isEmpty, seen.insert(value).inserted else { return nil }
            return value
        }
        return normalized.isEmpty ? nil : normalized
    }
}

public enum ClipboardHistoryOrdering {
    public static func newestFirst(_ items: [ClipboardItem]) -> [ClipboardItem] {
        items.sorted(by: isNewer)
    }

    public static func pinnedFirst(_ items: [ClipboardItem]) -> [ClipboardItem] {
        pinnedItems(items) + newestFirst(items.filter { !$0.isPinned })
    }

    public static func pinnedItems(_ items: [ClipboardItem]) -> [ClipboardItem] {
        items.filter(\.isPinned).sorted { lhs, rhs in
            switch (lhs.pinnedOrder, rhs.pinnedOrder) {
            case let (lhsOrder?, rhsOrder?) where lhsOrder != rhsOrder:
                return lhsOrder < rhsOrder
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return isNewer(lhs, rhs)
            }
        }
    }

    private static func isNewer(_ lhs: ClipboardItem, _ rhs: ClipboardItem) -> Bool {
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt > rhs.createdAt
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}

public extension ClipboardItem {
    func preparedForProtection(content fullContent: String) -> ClipboardItem {
        ClipboardItem(
            id: id,
            content: fullContent,
            kind: kind,
            createdAt: createdAt,
            isPinned: isPinned,
            pinnedOrder: pinnedOrder,
            containsSensitiveData: containsSensitiveData,
            sourceAppName: sourceAppName,
            sourceBundleIdentifier: sourceBundleIdentifier,
            imageFileName: nil,
            imageWidth: nil,
            imageHeight: nil,
            imageByteCount: nil,
            imageDigest: nil,
            imagePerceptualHash: nil,
            imageSourceURL: imageSourceURL,
            imageOriginalPath: nil,
            linkMetadata: linkMetadata,
            detectedBarcodes: detectedBarcodes,
            filePaths: nil,
            richTextRTFBase64: richTextRTFBase64,
            richTextHTML: richTextHTML,
            pasteboardRepresentations: pasteboardRepresentations,
            contentDigest: contentDigest ?? ContentDigest.sha256Hex(for: fullContent),
            contentCharacterCount: contentCharacterCount ?? fullContent.count,
            contentLineCount: contentLineCount,
            contentByteCount: contentByteCount ?? fullContent.utf8.count,
            ocrText: ocrText,
            userTitle: userTitle,
            userNote: userNote,
            tags: tags,
            protectionState: .unlocked
        )
    }

    func externalizedContent(fileName: String, digest: String? = nil) -> ClipboardItem {
        ClipboardItem(
            id: id,
            content: TextClipping.clippedText(
                from: content,
                maxCharacters: TextClipping.initialDetailCharacterLimit
            ).text,
            kind: kind,
            createdAt: createdAt,
            isPinned: isPinned,
            pinnedOrder: pinnedOrder,
            containsSensitiveData: containsSensitiveData,
            sourceAppName: sourceAppName,
            sourceBundleIdentifier: sourceBundleIdentifier,
            imageFileName: imageFileName,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            imageByteCount: imageByteCount,
            imageDigest: imageDigest,
            imagePerceptualHash: imagePerceptualHash,
            imageSourceURL: imageSourceURL,
            imageOriginalPath: imageOriginalPath,
            linkMetadata: linkMetadata,
            detectedBarcodes: detectedBarcodes,
            filePaths: filePaths,
            richTextRTFBase64: richTextRTFBase64,
            richTextHTML: richTextHTML,
            pasteboardRepresentations: pasteboardRepresentations,
            contentFileName: fileName,
            contentDigest: digest ?? contentDigest ?? ContentDigest.sha256Hex(for: content),
            contentCharacterCount: content.count,
            contentLineCount: content.reduce(1) { count, character in
                character.isNewline ? count + 1 : count
            },
            contentByteCount: content.utf8.count,
            ocrText: ocrText,
            userTitle: userTitle,
            userNote: userNote,
            tags: tags,
            protectionState: protectionState
        )
    }
}
