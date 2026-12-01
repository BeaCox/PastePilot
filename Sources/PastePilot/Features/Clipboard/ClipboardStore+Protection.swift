import Foundation
import PastePilotCore

extension ClipboardStore {
    var hasProtectedItems: Bool {
        items.contains(where: \.isProtected)
    }

    var hasLockedProtectedItems: Bool {
        items.contains { $0.protectionState == .locked }
    }

    func canProtect(_ item: ClipboardItem) -> Bool {
        !item.isProtected && item.kind != .image && item.kind != .file
    }

    @discardableResult
    func unlockProtectedHistory() async -> Bool {
        do {
            let performedAuthentication = try await ensureProtectedHistoryUnlocked()
            reloadItemsForProtectionState()
            if performedAuthentication {
                noticePoster.post(PastePilotNotice(
                    "Protected history unlocked".localized,
                    style: .success
                ))
            }
            return true
        } catch {
            logger.log("PastePilot could not unlock protected history: \(error)")
            noticePoster.post(PastePilotNotice(
                "Protected history could not be unlocked".localized,
                style: .error
            ))
            return false
        }
    }

    func lockProtectedHistory(postsNotice: Bool = true) {
        historyWriteQueue.flush()
        protectedHistoryVault.lockVault()
        reloadItemsForProtectionState()
        protectedHistoryLockTask?.cancel()
        protectedHistoryLockTask = nil
        protectedHistoryAuthenticationTask?.cancel()
        protectedHistoryAuthenticationTask = nil
        if postsNotice {
            noticePoster.post(PastePilotNotice("Protected history locked".localized))
        }
    }

    @discardableResult
    func protect(_ id: UUID) async -> Bool {
        guard let original = items.first(where: { $0.id == id }),
              canProtect(original),
              content(for: original) != nil else {
            return false
        }
        let wasUnlocked = protectedHistoryVault.isUnlocked
        do {
            if !protectedHistoryVault.isUnlocked {
                _ = try await ensureProtectedHistoryUnlocked()
            }
            guard let index = items.firstIndex(where: { $0.id == id }),
                  case let currentItem = items[index],
                  canProtect(currentItem),
                  let currentFullContent = content(for: currentItem) else {
                if !wasUnlocked {
                    lockProtectedHistory(postsNotice: false)
                }
                return false
            }
            historyWriteQueue.flush()
            let resolvedRichText = richText(for: currentItem)
            let resolvedRepresentations = pasteboardRepresentations(for: currentItem)
            let hydratedItem = ClipboardItem(
                id: currentItem.id,
                content: currentItem.content,
                kind: currentItem.kind,
                createdAt: currentItem.createdAt,
                isPinned: currentItem.isPinned,
                pinnedOrder: currentItem.pinnedOrder,
                containsSensitiveData: currentItem.containsSensitiveData,
                sourceAppName: currentItem.sourceAppName,
                sourceBundleIdentifier: currentItem.sourceBundleIdentifier,
                imageFileName: currentItem.imageFileName,
                imageWidth: currentItem.imageWidth,
                imageHeight: currentItem.imageHeight,
                imageByteCount: currentItem.imageByteCount,
                imageDigest: currentItem.imageDigest,
                imagePerceptualHash: currentItem.imagePerceptualHash,
                imageSourceURL: currentItem.imageSourceURL,
                imageOriginalPath: currentItem.imageOriginalPath,
                linkMetadata: currentItem.linkMetadata,
                detectedBarcodes: currentItem.detectedBarcodes,
                filePaths: currentItem.filePaths,
                richTextRTFBase64: resolvedRichText?.rtfBase64 ?? currentItem.richTextRTFBase64,
                richTextHTML: resolvedRichText?.html ?? currentItem.richTextHTML,
                pasteboardRepresentations: resolvedRepresentations.isEmpty
                    ? currentItem.pasteboardRepresentations
                    : resolvedRepresentations,
                contentFileName: currentItem.contentFileName,
                contentDigest: currentItem.contentDigest,
                contentCharacterCount: currentItem.contentCharacterCount,
                contentLineCount: currentItem.contentLineCount,
                contentByteCount: currentItem.contentByteCount,
                ocrText: currentItem.ocrText,
                userTitle: currentItem.userTitle,
                userNote: currentItem.userNote,
                tags: currentItem.tags,
                protectionState: currentItem.protectionState
            )
            items[index] = hydratedItem.preparedForProtection(content: currentFullContent)
            let itemsToSave = items
            let repository = historyRepository
            do {
                try await Task.detached(priority: .userInitiated) {
                    try repository.save(itemsToSave)
                }.value
            } catch {
                if let rollbackIndex = items.firstIndex(where: { $0.id == id }) {
                    items[rollbackIndex] = currentItem
                }
                throw error
            }
            deleteTextFile(for: currentItem)
            do {
                try await Task.detached(priority: .utility) {
                    try repository.securelyCompactDatabase()
                }.value
            } catch {
                logger.log(
                    "PastePilot protected an item but could not compact old database pages: \(error)"
                )
            }
            lockProtectedHistory(postsNotice: false)
            noticePoster.post(PastePilotNotice(
                "Item protected and locked".localized,
                style: .success
            ))
            return true
        } catch {
            if !wasUnlocked, protectedHistoryVault.isUnlocked {
                lockProtectedHistory(postsNotice: false)
            }
            logger.log("PastePilot could not protect history item: \(error)")
            noticePoster.post(PastePilotNotice(
                "Item could not be protected".localized,
                style: .error
            ))
            return false
        }
    }

    @discardableResult
    func removeProtection(_ id: UUID) async -> Bool {
        guard items.contains(where: { $0.id == id && $0.isProtected }) else {
            return false
        }
        if !protectedHistoryVault.isUnlocked,
           !(await unlockProtectedHistory()) {
            return false
        }
        guard let index = items.firstIndex(where: { $0.id == id }),
              items[index].protectionState == .unlocked else {
            return false
        }
        items[index].protectionState = nil
        _ = externalizeLoadedLargeTextContent()
        save()
        historyWriteQueue.flush()
        noticePoster.post(PastePilotNotice(
            "Item removed from protected storage".localized,
            style: .success
        ))
        return true
    }

    private func ensureProtectedHistoryUnlocked() async throws -> Bool {
        if protectedHistoryVault.isUnlocked {
            scheduleProtectedHistoryLock()
            return false
        }
        if let protectedHistoryAuthenticationTask {
            try await protectedHistoryAuthenticationTask.value
            scheduleProtectedHistoryLock()
            return false
        }

        let authenticator = protectedHistoryAuthenticator
        let vault = protectedHistoryVault
        let timeout = TimeInterval(settings.protectedHistoryUnlockTimeoutSeconds)
        let task = Task {
            let authenticationContext = try await authenticator.authenticate()
            try vault.unlock(
                timeout: timeout,
                authenticationContext: authenticationContext
            )
        }
        protectedHistoryAuthenticationTask = task
        defer { protectedHistoryAuthenticationTask = nil }
        try await task.value
        scheduleProtectedHistoryLock()
        return true
    }

    private func scheduleProtectedHistoryLock() {
        protectedHistoryLockTask?.cancel()
        let timeout = settings.protectedHistoryUnlockTimeoutSeconds
        protectedHistoryLockTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            self?.lockProtectedHistory()
        }
    }

    private func reloadItemsForProtectionState() {
        items = historyRepository.load(includeHeavyPayloads: false).items
        sortItems()
    }
}
