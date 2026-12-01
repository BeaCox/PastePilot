import AppKit
import Foundation
import PastePilotCore

@MainActor
final class ClipboardStore: ObservableObject {
    @Published var items: [ClipboardItem] = [] {
        didSet { itemsRevision &+= 1 }
    }
    private(set) var itemsRevision: UInt64 = 0

    let pasteboard: NSPasteboard
    let settings: AppSettings
    let historyRepository: HistoryRepository
    let protectedHistoryVault: ProtectedHistoryVault
    let historyWriteQueue: HistoryWriteQueue
    let imageStore: ClipboardImageStore
    let textStore: ClipboardTextStore
    let imageProcessingQueue: ClipboardImageProcessingQueue
    let textWriteQueue: ClipboardTextWriteQueue
    let pasteboardCaptureQueue: any ClipboardCapturing
    let ocrService: any OCRService
    let linkMetadataService: any LinkMetadataService
    let barcodeDetectionService: any BarcodeDetectionService
    let protectedHistoryAuthenticator: any ProtectedHistoryAuthenticating
    let noticePoster: any PastePilotNoticePosting
    let logger: any PastePilotLogging
    nonisolated(unsafe) var timer: Timer?
    var lastChangeCount: Int
    var pendingCaptureChangeCount: Int?
    var ocrTasksByItemID: [UUID: Task<Void, Never>] = [:]
    var ocrTaskTokensByItemID: [UUID: UUID] = [:]
    var batchOCRTask: Task<Void, Never>?
    var linkMetadataTasksByItemID: [UUID: Task<Void, Never>] = [:]
    var linkMetadataTaskTokensByItemID: [UUID: UUID] = [:]
    var barcodeTasksByItemID: [UUID: Task<Void, Never>] = [:]
    var barcodeTaskTokensByItemID: [UUID: UUID] = [:]
    var batchBarcodeTask: Task<Void, Never>?
    var ignoredContent: String?
    var ignoreNextCopyBaselineChangeCount: Int?
    var lastPurgeCheck: Date = .distantPast
    var imageSaveGeneration = 0
    var discardAllImageSavesBeforeGeneration = 0
    var deletedImageDigestGenerations: [String: Int] = [:]
    var protectedHistoryLockTask: Task<Void, Never>?
    var protectedHistoryAuthenticationTask: Task<Void, Error>?
    let thumbnailCache = NSCache<NSString, NSImage>()
    let previewImageCache = NSCache<NSString, NSImage>()
    var cachedThumbnailKeysByFileName: [String: Set<String>] = [:]

    struct PendingDeletion {
        let item: ClipboardItem
        let task: Task<Void, Never>
    }
    var pendingDeletions: [UUID: PendingDeletion] = [:]

    init(
        pasteboard: NSPasteboard = .general,
        settings: AppSettings? = nil,
        dataDirectoryURL: URL? = nil,
        pasteboardCaptureQueue: any ClipboardCapturing = ClipboardCaptureQueue(),
        textWriteQueue: ClipboardTextWriteQueue = ClipboardTextWriteQueue(),
        ocrService: any OCRService = VisionOCRService(),
        linkMetadataService: any LinkMetadataService = URLSessionLinkMetadataService(),
        barcodeDetectionService: any BarcodeDetectionService = VisionBarcodeDetectionService(),
        protectedHistoryVault: ProtectedHistoryVault = ProtectedHistoryVault(),
        protectedHistoryAuthenticator: any ProtectedHistoryAuthenticating = ProtectedHistoryAuthenticator(),
        noticePoster: any PastePilotNoticePosting = NotificationCenterPastePilotNoticePoster(),
        logger: any PastePilotLogging = NSLogPastePilotLogger()
    ) {
        let dataDirectoryURL = dataDirectoryURL ?? Self.defaultDataDirectoryURL
        let historyRepository = HistoryRepository(
            dataDirectoryURL: dataDirectoryURL,
            protectedHistoryVault: protectedHistoryVault
        )
        self.pasteboard = pasteboard
        self.settings = settings ?? .shared
        self.historyRepository = historyRepository
        self.protectedHistoryVault = protectedHistoryVault
        self.historyWriteQueue = HistoryWriteQueue(repository: historyRepository)
        self.imageStore = ClipboardImageStore(
            directoryURL: dataDirectoryURL.appendingPathComponent("images", isDirectory: true)
        )
        self.textStore = ClipboardTextStore(
            directoryURL: dataDirectoryURL.appendingPathComponent("text", isDirectory: true)
        )
        self.imageProcessingQueue = ClipboardImageProcessingQueue()
        self.textWriteQueue = textWriteQueue
        self.pasteboardCaptureQueue = pasteboardCaptureQueue
        self.ocrService = ocrService
        self.linkMetadataService = linkMetadataService
        self.barcodeDetectionService = barcodeDetectionService
        self.protectedHistoryAuthenticator = protectedHistoryAuthenticator
        self.noticePoster = noticePoster
        self.logger = logger
        self.lastChangeCount = pasteboard.changeCount
        thumbnailCache.countLimit = 200
        thumbnailCache.totalCostLimit = 20 * 1_024 * 1_024
        previewImageCache.countLimit = 12
        previewImageCache.totalCostLimit = 64 * 1_024 * 1_024
        load()
    }

    deinit {
        timer?.invalidate()
        batchOCRTask?.cancel()
        ocrTasksByItemID.values.forEach { $0.cancel() }
        linkMetadataTasksByItemID.values.forEach { $0.cancel() }
        batchBarcodeTask?.cancel()
        barcodeTasksByItemID.values.forEach { $0.cancel() }
        protectedHistoryLockTask?.cancel()
        protectedHistoryAuthenticationTask?.cancel()
        historyWriteQueue.flush()
    }

    func startMonitoring() {
        timer?.invalidate()
        let pollingTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.captureIfNeeded() }
        }
        pollingTimer.tolerance = 0.2
        timer = pollingTimer
    }

    func stopMonitoring() {
        timer?.invalidate()
        timer = nil
    }

    func captureCurrentClipboard() {
        pendingCaptureChangeCount = nil
        lastChangeCount = -1
        captureIfNeeded()
    }

    func acknowledgeCurrentClipboard() {
        pendingCaptureChangeCount = nil
        lastChangeCount = pasteboard.changeCount
    }

    func ignoreNextCopy() {
        ignoreNextCopyBaselineChangeCount = pasteboard.changeCount
        pendingCaptureChangeCount = nil
        noticePoster.post(
            PastePilotNotice(
                "Next copied item will be ignored".localized,
                style: .success
            )
        )
    }

    func copy(_ content: String) {
        ignoredContent = content
        pasteboard.clearContents()
        pasteboard.setString(content, forType: .string)
        pendingCaptureChangeCount = nil
        lastChangeCount = pasteboard.changeCount
    }

    func copyOriginalItem(_ item: ClipboardItem) -> Bool {
        guard item.protectionState != .locked else { return false }
        if copyPasteboardRepresentations(for: item) {
            return true
        }
        if item.kind == .file {
            return copyFiles(item.fileURLs)
        }
        if item.kind == .richText, item.hasRichText {
            return copyRichText(for: item)
        }
        if let fileName = item.imageFileName {
            return copyImage(fileName: fileName)
        }
        guard let content = content(for: item) else { return false }
        copy(content)
        return true
    }

    func copyPasteboardRepresentations(for item: ClipboardItem) -> Bool {
        let representations = pasteboardRepresentations(for: item)
        guard !representations.isEmpty else {
            return false
        }

        let groupedRepresentations = Dictionary(
            grouping: representations.enumerated(),
            by: { $0.element.itemIndex }
        )
        let pasteboardItems = groupedRepresentations.keys.sorted().compactMap { itemIndex in
            let pasteboardItem = NSPasteboardItem()
            let didSetAnyType = groupedRepresentations[itemIndex, default: []]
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
        let succeeded = pasteboard.writeObjects(pasteboardItems)
        if succeeded {
            pendingCaptureChangeCount = nil
            lastChangeCount = pasteboard.changeCount
        }
        return succeeded
    }

    func copyImage(fileName: String) -> Bool {
        guard let image = imageStore.image(fileName: fileName) else { return false }
        pasteboard.clearContents()
        let succeeded = pasteboard.writeObjects([image])
        pendingCaptureChangeCount = nil
        lastChangeCount = pasteboard.changeCount
        return succeeded
    }

    func copyFiles(_ urls: [URL]) -> Bool {
        let existingURLs = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existingURLs.isEmpty else { return false }
        pasteboard.clearContents()
        let succeeded = pasteboard.writeObjects(existingURLs as [NSURL])
        pendingCaptureChangeCount = nil
        lastChangeCount = pasteboard.changeCount
        return succeeded
    }

    func copyRichText(for item: ClipboardItem) -> Bool {
        if copyPasteboardRepresentations(for: item) {
            return true
        }

        let resolvedRichText = richText(for: item)
        let rtfData = resolvedRichText?.rtfBase64.flatMap {
            Data(base64Encoded: $0)
        }
        let html = resolvedRichText?.html
        guard rtfData != nil || html != nil else { return false }

        pasteboard.clearContents()
        var wroteRichText = false
        if let rtfData {
            wroteRichText = pasteboard.setData(rtfData, forType: .rtf)
                || wroteRichText
        }
        if let html {
            wroteRichText = pasteboard.setString(html, forType: .html)
                || wroteRichText
        }
        let wrotePlainText = pasteboard.setString(
            content(for: item) ?? item.content,
            forType: .string
        )
        if wroteRichText || wrotePlainText {
            pendingCaptureChangeCount = nil
            lastChangeCount = pasteboard.changeCount
        }
        return wroteRichText
    }

    func richText(for item: ClipboardItem) -> (rtfBase64: String?, html: String?)? {
        guard item.protectionState != .locked else { return nil }
        if item.richTextRTFBase64 != nil || item.richTextHTML != nil {
            return (item.richTextRTFBase64, item.richTextHTML)
        }
        guard item.hasDeferredRichText else { return nil }
        return (try? historyRepository.richText(for: item.id)) ?? nil
    }

    func pasteboardRepresentations(
        for item: ClipboardItem
    ) -> [ClipboardPasteboardRepresentation] {
        guard item.protectionState != .locked else { return [] }
        if let representations = item.pasteboardRepresentations,
           !representations.isEmpty {
            return representations
        }
        guard item.hasDeferredPasteboardRepresentations else { return [] }
        return (try? historyRepository.pasteboardRepresentations(for: item.id)) ?? []
    }

    func content(for item: ClipboardItem) -> String? {
        guard let fileName = item.contentFileName else {
            return item.content
        }
        return textStore.content(fileName: fileName)
    }

    func previewSnippet(
        for item: ClipboardItem,
        maxCharacters: Int,
        revealsSensitiveContent: Bool
    ) -> TextPreview.Snippet {
        guard let fileName = item.contentFileName,
              let prefix = textStore.prefix(
                fileName: fileName,
                maxCharacters: maxCharacters
              ) else {
            return TextPreview.detailSnippet(
                for: item,
                revealsSensitiveContent: revealsSensitiveContent,
                maxCharacters: maxCharacters,
                userPatterns: settings.userSensitivePatterns
            )
        }

        let isTruncated = (item.contentCharacterCount ?? prefix.count) > prefix.count
        guard item.requiresSensitiveContentReveal && !revealsSensitiveContent else {
            return TextPreview.Snippet(text: prefix, isTruncated: isTruncated)
        }
        return TextPreview.Snippet(
            text: ContentAnalyzer.redacted(
                prefix,
                userPatterns: settings.userSensitivePatterns
            ),
            isTruncated: isTruncated
        )
    }

    func externalContentSearchTargets() -> [(id: UUID, fileName: String)] {
        items.compactMap { item in
            guard let fileName = item.contentFileName else { return nil }
            return (item.id, fileName)
        }
    }

    func importFiles(_ urls: [URL]) {
        captureFiles(urls: urls, source: (nil, nil), pasteboardChangeCount: nil)
    }

    func image(for item: ClipboardItem) -> NSImage? {
        guard let fileName = item.imageFileName else { return nil }
        let key = fileName as NSString
        if let cached = previewImageCache.object(forKey: key) {
            return cached
        }
        guard let image = imageStore.image(fileName: fileName) else { return nil }
        let pixelWidth = item.imageWidth ?? Int(max(image.size.width, 1))
        let pixelHeight = item.imageHeight ?? Int(max(image.size.height, 1))
        let cost = max(pixelWidth * pixelHeight * 4, 1)
        previewImageCache.setObject(image, forKey: key, cost: cost)
        return image
    }

    func thumbnail(for item: ClipboardItem, pointSize: CGFloat = 22) -> NSImage? {
        guard let fileName = item.imageFileName else { return nil }
        let cacheKey = "\(fileName)-\(Int(pointSize))"
        let key = cacheKey as NSString
        if let image = thumbnailCache.object(forKey: key) {
            return image
        }
        guard let image = imageStore.thumbnail(
            fileName: fileName,
            pointSize: pointSize
        ) else {
            return nil
        }
        let pixels = max(Int(ceil(pointSize * 2)), 1)
        let cost = pixels * pixels * 4
        thumbnailCache.setObject(image, forKey: key, cost: cost)
        cachedThumbnailKeysByFileName[fileName, default: []].insert(cacheKey)
        return image
    }

    func imagePath(fileName: String) -> String {
        imageStore.path(fileName: fileName)
    }

    func togglePinned(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let pinnedIDs = ClipboardHistoryOrdering.pinnedItems(items).map(\.id)
        if items[index].isPinned {
            items[index].isPinned = false
            items[index].pinnedOrder = nil
            applyPinnedOrder(pinnedIDs.filter { $0 != id })
        } else {
            items[index].isPinned = true
            applyPinnedOrder([id] + pinnedIDs)
        }
        sortItems()
        save()
    }

    func updateUserMetadata(
        for id: UUID,
        title: String?,
        note: String?,
        tags: [String]?
    ) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].updateUserMetadata(
            title: title,
            note: note,
            tags: tags
        )
        save()
    }

    static let deleteUndoGracePeriod: Duration = .seconds(5)

    func delete(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items[index]
        cancelOCR(for: item.id)
        cancelEnrichment(for: item.id)
        // Mark the image digest deleted immediately (cheap, in-memory) so a
        // still-in-flight duplicate-image save for this digest is discarded
        // right away, even though the actual file cleanup is deferred below.
        markDeletedImageDigest(for: item)
        items.remove(at: index)
        save()
        schedulePendingDeletion(of: item)
    }

    private func schedulePendingDeletion(of item: ClipboardItem) {
        pendingDeletions[item.id]?.task.cancel()
        let task = Task { [weak self] in
            try? await Task.sleep(for: Self.deleteUndoGracePeriod)
            guard !Task.isCancelled else { return }
            self?.finalizePendingDeletion(item.id)
        }
        pendingDeletions[item.id] = PendingDeletion(item: item, task: task)
    }

    private func finalizePendingDeletion(_ id: UUID) {
        guard let pending = pendingDeletions.removeValue(forKey: id) else { return }
        pending.task.cancel()
        deleteImageFile(for: pending.item)
        deleteTextFile(for: pending.item)
    }

    func restoreDeletedItem(_ id: UUID) {
        guard let pending = pendingDeletions.removeValue(forKey: id) else { return }
        pending.task.cancel()
        guard !items.contains(where: { $0.id == id }) else { return }
        items.append(pending.item)
        sortItems()
        save()
    }

    func flushPendingDeletions() {
        for id in Array(pendingDeletions.keys) {
            finalizePendingDeletion(id)
        }
    }

    func clearUnpinned() {
        discardPendingImageSaves()
        let removedItems = items.filter { !$0.isPinned }
        cancelOCR(for: removedItems)
        removedItems.forEach(deleteStoredResources)
        items.removeAll { !$0.isPinned }
        save()
    }

    func applyHistoryLimit(_ limit: Int) {
        trimHistory(limit: limit)
        save()
    }

    func purgeExpired() {
        let timeout = settings.historyTimeoutSeconds
        guard timeout > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(timeout))
        let expired = items.filter { !$0.isPinned && $0.createdAt < cutoff }
        guard !expired.isEmpty else { return }
        cancelOCR(for: expired)
        expired.forEach(deleteStoredResources)
        items.removeAll { !$0.isPinned && $0.createdAt < cutoff }
        save()
    }

    func flushHistoryWrites() {
        historyWriteQueue.flush()
    }

    var dataDirectoryURL: URL {
        historyRepository.dataDirectoryURL
    }

    static var defaultDataDirectoryURL: URL {
        FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0].appendingPathComponent("PastePilot", isDirectory: true)
    }
}
