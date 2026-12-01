import AppKit
import Foundation
import GRDB
import LocalAuthentication
import Testing
import PastePilotCore
@testable import PastePilot

private struct FixedProtectedHistoryKeyStore: ProtectedHistoryKeyStoring {
    let key: Data

    init(byte: UInt8 = 0xA7) {
        key = Data(repeating: byte, count: 32)
    }

    func loadOrCreateKey(authenticationContext: LAContext?) throws -> Data {
        key
    }
}

private final class RecordingProtectedHistoryKeyStore: @unchecked Sendable,
    ProtectedHistoryKeyStoring {
    private let lock = NSLock()
    private let key = Data(repeating: 0xB4, count: 32)
    private var contexts: [LAContext?] = []

    func loadOrCreateKey(authenticationContext: LAContext?) throws -> Data {
        lock.withLock {
            contexts.append(authenticationContext)
        }
        return key
    }

    var loadCount: Int {
        lock.withLock { contexts.count }
    }

    var latestContext: LAContext? {
        lock.withLock { contexts.last ?? nil }
    }
}

private actor ControlledProtectedHistoryAuthenticator: ProtectedHistoryAuthenticating {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private(set) var authenticationCount = 0
    nonisolated let context = LAContext()

    func authenticate() async throws -> LAContext {
        authenticationCount += 1
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
        return context
    }

    func waitUntilAuthenticationStarts() async {
        while authenticationCount == 0 {
            await Task.yield()
        }
    }

    func succeed() {
        let pendingContinuations = continuations
        continuations.removeAll(keepingCapacity: false)
        pendingContinuations.forEach { $0.resume() }
    }
}

@Suite
struct ProtectedHistoryTests {
    @Test
    func vaultEncryptsAndRequiresUnlock() throws {
        let vault = ProtectedHistoryVault(
            keyStore: FixedProtectedHistoryKeyStore()
        )
        let plaintext = Data("private clipboard value".utf8)

        #expect(throws: ProtectedHistoryError.self) {
            try vault.encrypt(plaintext)
        }

        try vault.unlock(timeout: 60)
        let ciphertext = try vault.encrypt(plaintext)
        #expect(ciphertext != plaintext)
        #expect(try vault.decrypt(ciphertext) == plaintext)

        vault.lockVault()
        #expect(throws: ProtectedHistoryError.self) {
            try vault.decrypt(ciphertext)
        }
    }

    @Test
    func lockedItemsDoNotExposeClipboardActions() {
        let item = ClipboardItem(
            content: "Protected item",
            kind: .text,
            protectionState: .locked
        )

        #expect(ClipboardActionFactory.actions(for: item).isEmpty)
        #expect(ClipboardActionFactory.keyboardActions(for: item).isEmpty)
        if case let .copyItem(id) = ClipboardActionFactory.copyAction(for: item).effect {
            #expect(id == item.id)
        } else {
            Issue.record("Locked item copy must route through the guarded item path")
        }
    }

    @Test
    func repositoryReturnsPlaceholderWhileLockedAndRestoresPayloadAfterUnlock() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = ProtectedHistoryVault(
            keyStore: FixedProtectedHistoryKeyStore()
        )
        try vault.unlock(timeout: 60)
        let repository = HistoryRepository(
            dataDirectoryURL: directory,
            protectedHistoryVault: vault
        )
        let original = ClipboardItem(
            content: "api-token=protected-secret-417",
            kind: .json,
            containsSensitiveData: true,
            richTextHTML: "<b>protected-secret-417</b>",
            userTitle: "Production token",
            userNote: "Do not expose",
            tags: ["credential", "production"]
        ).preparedForProtection(content: "api-token=protected-secret-417")

        try repository.save([original])
        #expect(try repository.matchingIDs(query: "protected-secret-417").isEmpty)

        vault.lockVault()
        var locked = try #require(repository.load().items.first)
        #expect(locked.id == original.id)
        #expect(locked.protectionState == .locked)
        #expect(locked.content == "Protected item".localized)
        #expect(locked.userTitle == original.userTitle)
        #expect(locked.userNote == original.userNote)
        #expect(locked.tags == original.tags)
        #expect(
            try repository.matchingIDs(query: "production token") == [original.id]
        )
        #expect(try repository.matchingIDs(query: "credential") == [original.id])
        #expect(try repository.matchingIDs(query: "protected-secret-417").isEmpty)

        locked.isPinned = true
        locked.pinnedOrder = 3
        locked.updateUserMetadata(
            title: "Rotated production token",
            note: "Visible organizational note",
            tags: ["rotated", "credential"]
        )
        try repository.save([locked])

        try vault.unlock(timeout: 60)
        let restored = try #require(repository.load().items.first)
        #expect(restored.id == original.id)
        #expect(restored.content == original.content)
        #expect(restored.richTextHTML == original.richTextHTML)
        #expect(restored.userTitle == "Rotated production token")
        #expect(restored.userNote == "Visible organizational note")
        #expect(restored.tags == ["rotated", "credential"])
        #expect(restored.isPinned)
        #expect(restored.pinnedOrder == 3)
        #expect(restored.protectionState == .unlocked)
    }

    @Test
    func legacyEncryptedMetadataMigratesWithoutLossOnFirstUnlock() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = ProtectedHistoryVault(
            keyStore: FixedProtectedHistoryKeyStore()
        )
        try vault.unlock(timeout: 60)
        let repository = HistoryRepository(
            dataDirectoryURL: directory,
            protectedHistoryVault: vault
        )
        let original = ClipboardItem(
            content: "legacy-protected-secret-2257",
            kind: .text,
            userTitle: "Legacy production key",
            userNote: "Migrated visible note"
        ).preparedForProtection(content: "legacy-protected-secret-2257")
        try repository.save([original])

        let database = try DatabaseQueue(
            path: directory.appendingPathComponent("history.sqlite").path
        )
        try database.write { db in
            try db.execute(
                sql: """
                    UPDATE items SET
                        user_title = NULL, user_note = NULL,
                        protected_metadata_version = 0
                    WHERE id = ?
                    """,
                arguments: [original.id.uuidString]
            )
            try db.execute(
                sql: "DELETE FROM search_index WHERE item_id = ?",
                arguments: [original.id.uuidString]
            )
        }

        let migrated = try #require(repository.load().items.first)
        #expect(migrated.userTitle == original.userTitle)
        #expect(migrated.userNote == original.userNote)
        #expect(
            try repository.matchingIDs(query: "legacy production") == [original.id]
        )

        vault.lockVault()
        let locked = try #require(repository.load().items.first)
        #expect(locked.protectionState == .locked)
        #expect(locked.userTitle == original.userTitle)
        #expect(locked.userNote == original.userNote)
    }

    @Test
    func clearingVisibleMetadataWhileLockedDoesNotRestoreEncryptedCopies() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = ProtectedHistoryVault(
            keyStore: FixedProtectedHistoryKeyStore()
        )
        try vault.unlock(timeout: 60)
        let repository = HistoryRepository(
            dataDirectoryURL: directory,
            protectedHistoryVault: vault
        )
        let original = ClipboardItem(
            content: "clear-metadata-secret-7742",
            kind: .text,
            userTitle: "Temporary title",
            userNote: "Temporary note"
        ).preparedForProtection(content: "clear-metadata-secret-7742")
        try repository.save([original])

        vault.lockVault()
        var locked = try #require(repository.load().items.first)
        locked.updateUserMetadata(title: nil, note: nil, tags: nil)
        try repository.save([locked])

        try vault.unlock(timeout: 60)
        let restored = try #require(repository.load().items.first)
        #expect(restored.content == original.content)
        #expect(restored.userTitle == nil)
        #expect(restored.userNote == nil)
    }

    @Test
    func plaintextItemCanBeMigratedWithoutLeavingSearchableDatabaseText() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = ProtectedHistoryVault(
            keyStore: FixedProtectedHistoryKeyStore()
        )
        try vault.unlock(timeout: 60)
        let repository = HistoryRepository(
            dataDirectoryURL: directory,
            protectedHistoryVault: vault
        )
        let secret = "migration-secret-8D1C2A91"
        let plaintext = ClipboardItem(
            content: secret,
            kind: .richText,
            richTextHTML: "<strong>\(secret)</strong>",
            pasteboardRepresentations: [
                ClipboardPasteboardRepresentation(
                    itemIndex: 0,
                    typeIdentifier: "public.utf8-plain-text",
                    data: Data(secret.utf8)
                )
            ],
            userNote: "Visible migration label"
        )

        try repository.save([plaintext])
        #expect(try repository.matchingIDs(query: secret) == [plaintext.id])

        try repository.save([
            plaintext.preparedForProtection(content: secret)
        ])
        try repository.securelyCompactDatabase()
        #expect(try repository.matchingIDs(query: secret).isEmpty)

        let secretData = Data(secret.utf8)
        let files = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey]
        )
        for file in files where file.lastPathComponent.hasPrefix("history.sqlite") {
            let data = try Data(contentsOf: file)
            #expect(data.range(of: secretData) == nil)
        }
    }

    @Test
    func lockedSummaryUsesVisibleMetadataWithoutExposingContent() {
        let titled = ClipboardItem(
            content: "Protected item",
            kind: .text,
            userTitle: "Production credential",
            userNote: "Used by deployment",
            protectionState: .locked
        )
        let noted = ClipboardItem(
            content: "Protected item",
            kind: .text,
            userNote: "Finance recovery code",
            protectionState: .locked
        )
        let unlabeled = ClipboardItem(
            content: "Protected item",
            kind: .text,
            protectionState: .locked
        )

        #expect(TextPreview.summary(for: titled) == "Production credential")
        #expect(TextPreview.summary(for: noted) == "Finance recovery code")
        #expect(TextPreview.summary(for: unlabeled) == "Protected item".localized)
    }

    @Test
    func unlockedProtectedSensitiveContentDoesNotRequireSeparateReveal() {
        let content = "api-token=protected-secret-417"
        let item = ClipboardItem(
            content: content,
            kind: .text,
            containsSensitiveData: true,
            protectionState: .unlocked
        )

        #expect(!item.requiresSensitiveContentReveal)
        #expect(
            TextPreview.detailSnippet(
                for: item,
                revealsSensitiveContent: false
            ).text == content
        )
    }

    @Test @MainActor
    func concurrentUnlockRequestsShareOneAuthentication() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "PastePilotTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let authenticator = ControlledProtectedHistoryAuthenticator()
        let keyStore = RecordingProtectedHistoryKeyStore()
        let noticePoster = CapturingNoticePoster()
        let vault = ProtectedHistoryVault(
            keyStore: keyStore
        )
        let store = ClipboardStore(
            pasteboard: NSPasteboard(name: .init("ProtectedHistoryUnlockTests")),
            settings: AppSettings(defaults: defaults),
            dataDirectoryURL: directory,
            protectedHistoryVault: vault,
            protectedHistoryAuthenticator: authenticator,
            noticePoster: noticePoster,
            logger: SilentPastePilotLogger()
        )

        let firstRequest = Task { await store.unlockProtectedHistory() }
        await authenticator.waitUntilAuthenticationStarts()
        let secondRequest = Task { await store.unlockProtectedHistory() }
        await Task.yield()
        await authenticator.succeed()

        #expect(await firstRequest.value)
        #expect(await secondRequest.value)
        #expect(await store.unlockProtectedHistory())
        let authenticationCount = await authenticator.authenticationCount
        #expect(authenticationCount == 1)
        #expect(keyStore.loadCount == 1)
        #expect(keyStore.latestContext === authenticator.context)
        #expect(
            noticePoster.notices.filter {
                $0.message == "Protected history unlocked".localized
            }.count == 1
        )
    }

    @Test @MainActor
    func primaryActionUnlocksAndCopiesProtectedItemInOneRequest() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "PastePilotTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: defaults)
        let authenticator = ControlledProtectedHistoryAuthenticator()
        let vault = ProtectedHistoryVault(
            keyStore: FixedProtectedHistoryKeyStore()
        )
        try vault.unlock(timeout: 60)
        let pasteboard = NSPasteboard(
            name: .init("ProtectedHistoryPrimaryActionTests")
        )
        let store = ClipboardStore(
            pasteboard: pasteboard,
            settings: settings,
            dataDirectoryURL: directory,
            protectedHistoryVault: vault,
            protectedHistoryAuthenticator: authenticator,
            logger: SilentPastePilotLogger()
        )
        let content = "protected-primary-action-8172"
        let protectedItem = ClipboardItem(content: content, kind: .text)
            .preparedForProtection(content: content)
        try store.historyRepository.save([protectedItem])
        store.lockProtectedHistory(postsNotice: false)

        let lockedItem = try #require(store.items.first)
        #expect(lockedItem.protectionState == .locked)

        let popover = MenuBarView(
            store: store,
            settings: settings,
            pasteStack: PasteStackController(
                isAccessibilityGranted: { true },
                postPasteShortcut: {}
            ),
            openSettings: {},
            openAbout: {},
            checkForUpdates: {},
            quit: {},
            closePopover: {},
            pasteAfterCopying: { .pasted },
            showAccessibilityRequired: {},
            resize: { _ in }
        )
        let action = Task {
            await popover.unlockAndPerformPrimaryAction(for: lockedItem.id)
        }
        await authenticator.waitUntilAuthenticationStarts()
        await authenticator.succeed()
        await action.value

        #expect(pasteboard.string(forType: .string) == content)
        #expect(store.items.first?.protectionState == .unlocked)
    }

    @Test @MainActor
    func unlockedProtectedItemsCanBeLockedManually() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "PastePilotTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let noticePoster = CapturingNoticePoster()
        let vault = ProtectedHistoryVault(
            keyStore: FixedProtectedHistoryKeyStore()
        )
        try vault.unlock(timeout: 60)
        let store = ClipboardStore(
            pasteboard: NSPasteboard(name: .init("ProtectedHistoryManualLockTests")),
            settings: AppSettings(defaults: defaults),
            dataDirectoryURL: directory,
            protectedHistoryVault: vault,
            noticePoster: noticePoster,
            logger: SilentPastePilotLogger()
        )
        let content = "manually-locked-secret-551"
        let protectedItem = ClipboardItem(content: content, kind: .text)
            .preparedForProtection(content: content)
        try store.historyRepository.save([protectedItem])
        store.items = store.historyRepository.load().items

        store.lockProtectedHistory()

        #expect(!vault.isUnlocked)
        let lockedItem = try #require(store.items.first)
        #expect(lockedItem.protectionState == .locked)
        #expect(lockedItem.content == "Protected item".localized)
        #expect(
            noticePoster.notices.last?.message
                == "Protected history locked".localized
        )
    }

    @Test @MainActor
    func movingItemToProtectedStorageLocksItImmediately() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "PastePilotTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let vault = ProtectedHistoryVault(
            keyStore: FixedProtectedHistoryKeyStore()
        )
        try vault.unlock(timeout: 60)
        let store = ClipboardStore(
            pasteboard: NSPasteboard(name: .init("ProtectedHistoryImmediateLockTests")),
            settings: AppSettings(defaults: defaults),
            dataDirectoryURL: directory,
            protectedHistoryVault: vault,
            logger: SilentPastePilotLogger()
        )
        let item = ClipboardItem(
            content: "credential-value-9081",
            kind: .text,
            userTitle: "Deployment credential",
            userNote: "Visible label"
        )
        store.items = [item]

        #expect(await store.protect(item.id))
        #expect(!vault.isUnlocked)
        let locked = try #require(store.items.first)
        #expect(locked.protectionState == .locked)
        #expect(locked.content == "Protected item".localized)
        #expect(locked.userTitle == "Deployment credential")
        #expect(locked.userNote == "Visible label")
    }

    @Test @MainActor
    func unlockedProtectedLargeTextIsNeverExternalizedToPlaintextFile() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "PastePilotTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let vault = ProtectedHistoryVault(
            keyStore: FixedProtectedHistoryKeyStore()
        )
        try vault.unlock(timeout: 60)
        let store = ClipboardStore(
            pasteboard: NSPasteboard(name: .init("ProtectedHistoryTests")),
            settings: AppSettings(defaults: defaults),
            dataDirectoryURL: directory,
            protectedHistoryVault: vault,
            logger: SilentPastePilotLogger()
        )
        let content = String(
            repeating: "s",
            count: ClipboardTextStore.externalizationByteLimit + 1
        )
        store.items = [
            ClipboardItem(content: content, kind: .text)
                .preparedForProtection(content: content)
        ]

        #expect(!store.externalizeLoadedLargeTextContent())
        #expect(store.items.first?.contentFileName == nil)
        #expect(
            (try? FileManager.default.contentsOfDirectory(
                at: store.textStore.directoryURL,
                includingPropertiesForKeys: nil
            ))?.isEmpty != false
        )
    }

    @Test @MainActor
    func protectPreservesConcurrentMetadataEditsDuringAuthentication() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "PastePilotTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let vault = ProtectedHistoryVault(
            keyStore: FixedProtectedHistoryKeyStore()
        )
        let authenticator = ControlledProtectedHistoryAuthenticator()
        let store = ClipboardStore(
            pasteboard: NSPasteboard(name: .init("ProtectedHistoryConcurrentEditTests")),
            settings: AppSettings(defaults: defaults),
            dataDirectoryURL: directory,
            protectedHistoryVault: vault,
            protectedHistoryAuthenticator: authenticator,
            logger: SilentPastePilotLogger()
        )
        let item = ClipboardItem(
            content: "secret-token-77",
            kind: .text
        )
        store.items = [item]

        let protectTask = Task {
            await store.protect(item.id)
        }
        await authenticator.waitUntilAuthenticationStarts()
        store.updateUserMetadata(
            for: item.id,
            title: "Updated while authenticating",
            note: "Keep this note",
            tags: ["prod"]
        )
        store.togglePinned(item.id)
        await authenticator.succeed()

        #expect(await protectTask.value)
        let locked = try #require(store.items.first { $0.id == item.id })
        #expect(locked.protectionState == .locked)
        #expect(locked.isPinned)
        #expect(locked.userTitle == "Updated while authenticating")
        #expect(locked.userNote == "Keep this note")
        #expect(locked.tags == ["prod"])
    }

    @Test @MainActor
    func protectingLazyLoadedRichTextItemPreservesFormattingAndRepresentations() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "PastePilotTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let vault = ProtectedHistoryVault(
            keyStore: FixedProtectedHistoryKeyStore()
        )
        let html = "<b>Protected Rich Text</b>"
        let representation = ClipboardPasteboardRepresentation(
            typeIdentifier: "public.html",
            data: Data(html.utf8)
        )
        let original = ClipboardItem(
            content: "Protected Rich Text",
            kind: .richText,
            richTextHTML: html,
            pasteboardRepresentations: [representation]
        )
        try HistoryRepository(
            dataDirectoryURL: directory,
            protectedHistoryVault: vault
        ).save([original])

        let store = ClipboardStore(
            pasteboard: NSPasteboard(name: .init("ProtectedLazyProtectTests")),
            settings: AppSettings(defaults: defaults),
            dataDirectoryURL: directory,
            protectedHistoryVault: vault,
            protectedHistoryAuthenticator: ControlledProtectedHistoryAuthenticator(),
            logger: SilentPastePilotLogger()
        )
        let lazyItem = try #require(store.items.first)
        #expect(lazyItem.richTextHTML == nil)
        #expect(lazyItem.pasteboardRepresentations == nil)

        try vault.unlock(timeout: 60)
        #expect(await store.protect(original.id))

        try vault.unlock(timeout: 60)
        let unlocked = try #require(
            HistoryRepository(
                dataDirectoryURL: directory,
                protectedHistoryVault: vault
            ).load(includeHeavyPayloads: false).items.first
        )
        #expect(unlocked.protectionState == .unlocked)
        #expect(unlocked.richTextHTML == html)
        #expect(unlocked.pasteboardRepresentations == [representation])
    }
}
