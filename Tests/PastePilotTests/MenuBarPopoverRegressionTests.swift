import AppKit
import Carbon
import Foundation
import SwiftUI
import Testing
import PastePilotCore
@testable import PastePilot

@MainActor
@Suite(.serialized)
struct MenuBarPopoverRegressionTests {
    @Test
    func searchKeepsPinnedAndFullTextMatchesInStableSections() {
        let pinned = ClipboardItem(
            content: "needle pinned",
            kind: .markdown,
            createdAt: Date(timeIntervalSince1970: 1),
            isPinned: true
        )
        let externalMatch = ClipboardItem(
            content: "large content prefix",
            kind: .text,
            createdAt: Date(timeIntervalSince1970: 2),
            sourceAppName: "Terminal",
            contentFileName: "large.txt"
        )
        let inlineMatch = ClipboardItem(
            content: "needle recent",
            kind: .command,
            createdAt: Date(timeIntervalSince1970: 3),
            sourceAppName: "Terminal"
        )
        let ocrMatch = ClipboardItem(
            content: "screenshot",
            kind: .image,
            createdAt: Date(timeIntervalSince1970: 4),
            imageFileName: "screen.png",
            ocrText: "needle from image"
        )
        let hidden = ClipboardItem(
            content: "unrelated",
            kind: .text,
            createdAt: Date(timeIntervalSince1970: 5)
        )
        var fullTextSearch = FullTextSearchState()
        let token = fullTextSearch.start(query: "needle")
        fullTextSearch.finish(token: token, ids: [externalMatch.id])

        let filtered = MenuBarPopoverState.filteredItems(
            from: [hidden, externalMatch, inlineMatch, ocrMatch, pinned],
            searchText: "needle",
            fullTextSearch: fullTextSearch
        )

        #expect(filtered.map(\.id) == [
            pinned.id,
            ocrMatch.id,
            inlineMatch.id,
            externalMatch.id
        ])
        #expect(MenuBarPopoverState.shouldShowPinnedHeader(at: 0, in: filtered))
        #expect(MenuBarPopoverState.shouldShowRecentHeader(at: 1, in: filtered))
        #expect(!MenuBarPopoverState.shouldShowRecentHeader(at: 2, in: filtered))
        #expect(
            MenuBarPopoverState.preferredSize(for: filtered)
                == CGSize(width: 400, height: 262)
        )

        let terminalOnly = MenuBarPopoverState.filteredItems(
            from: [hidden, externalMatch, inlineMatch, ocrMatch, pinned],
            searchText: "app:Terminal",
            fullTextSearch: FullTextSearchState()
        )
        #expect(terminalOnly.map(\.id) == [inlineMatch.id, externalMatch.id])
    }

    @Test
    func pinnedOrderOwnsNumberShortcutsUntilSearchIsActive() throws {
        let firstPinned = ClipboardItem(
            content: "first shortcut",
            kind: .text,
            createdAt: Date(timeIntervalSince1970: 1),
            isPinned: true,
            pinnedOrder: 0
        )
        let secondPinned = ClipboardItem(
            content: "second shortcut needle",
            kind: .text,
            createdAt: Date(timeIntervalSince1970: 3),
            isPinned: true,
            pinnedOrder: 1
        )
        let recent = ClipboardItem(
            content: "recent needle",
            kind: .text,
            createdAt: Date(timeIntervalSince1970: 4)
        )
        let unfiltered = MenuBarPopoverState.filteredItems(
            from: [recent, secondPinned, firstPinned],
            searchText: "",
            fullTextSearch: FullTextSearchState()
        )

        #expect(unfiltered.map(\.id) == [firstPinned.id, secondPinned.id, recent.id])
        #expect(
            MenuBarPopoverState.shortcutItem(
                number: 1,
                in: unfiltered,
                searchText: ""
            )?.id == firstPinned.id
        )
        #expect(
            MenuBarPopoverState.shortcutItem(
                number: 2,
                in: unfiltered,
                searchText: ""
            )?.id == secondPinned.id
        )
        #expect(
            MenuBarPopoverState.shortcutItem(
                number: 3,
                in: unfiltered,
                searchText: ""
            ) == nil
        )
        #expect(
            MenuBarPopoverState.shortcutNumber(
                for: recent,
                at: 2,
                searchText: ""
            ) == nil
        )

        let searched = MenuBarPopoverState.filteredItems(
            from: unfiltered,
            searchText: "needle",
            fullTextSearch: FullTextSearchState()
        )
        #expect(searched.map(\.id) == [secondPinned.id, recent.id])
        #expect(
            MenuBarPopoverState.shortcutItem(
                number: 2,
                in: searched,
                searchText: "needle"
            )?.id == recent.id
        )
        #expect(
            MenuBarPopoverState.shortcutNumber(
                for: recent,
                at: 1,
                searchText: "needle"
            ) == 2
        )
    }

    @Test
    func emptyStatesDistinguishWaitingSearchingAndNoResults() {
        #expect(
            MenuBarPopoverState.emptyState(itemCount: 0, isSearching: false)
                == MenuBarPopoverEmptyState(
                    title: "Waiting for content".localized,
                    systemImage: "clipboard",
                    description: "Copied content will appear here automatically.".localized
                )
        )
        #expect(
            MenuBarPopoverState.emptyState(itemCount: 3, isSearching: true)
                == MenuBarPopoverEmptyState(
                    title: "Searching…".localized,
                    systemImage: "magnifyingglass",
                    description: "Scanning large clipboard items.".localized
                )
        )
        #expect(
            MenuBarPopoverState.emptyState(itemCount: 3, isSearching: false)
                == MenuBarPopoverEmptyState(
                    title: "No search results".localized,
                    systemImage: "magnifyingglass",
                    description: "Try searching for other content or types.".localized
                )
        )
    }

    @Test
    func historyRowsExposeSelectionOrganizationAndPrivacyToVoiceOver() {
        let item = ClipboardItem(
            content: "api token",
            kind: .text,
            isPinned: true,
            containsSensitiveData: true,
            tags: ["work", "urgent"]
        )

        let description = MenuBarPopoverState.accessibilityDescription(
            for: item,
            summary: "••• token",
            isSelected: true,
            pasteStackPosition: 2,
            shortcutNumber: 1
        )

        #expect(description.label == "\(ContentKind.text.localizedTitle), ••• token")
        #expect(description.value.contains("Selected".localized))
        #expect(description.value.contains("Pinned".localized))
        #expect(description.value.contains("Sensitive content hidden".localized))
        #expect(description.value.contains("Tags: %@".localized("work, urgent")))
        #expect(description.value.contains("Paste stack position %d".localized(2)))
        #expect(description.value.contains("Keyboard shortcut: Command-%d".localized(1)))
        #expect(description.hint == "Copies the original clipboard content.".localized)

        var lockedItem = item
        lockedItem.protectionState = .locked
        let lockedDescription = MenuBarPopoverState.accessibilityDescription(
            for: lockedItem,
            summary: "Protected item".localized,
            isSelected: false,
            pasteStackPosition: nil,
            shortcutNumber: nil
        )
        #expect(lockedDescription.value.contains("Protected item locked".localized))
        #expect(!lockedDescription.value.contains("Sensitive content hidden".localized))
        #expect(lockedDescription.hint == "Unlocks protected content.".localized)
    }

    @Test
    func sensitiveImagePreviewStaysHiddenUntilExplicitlyRevealed() {
        let sensitiveImage = ClipboardItem(
            content: "screenshot",
            kind: .image,
            containsSensitiveData: true,
            imageFileName: "sensitive.png"
        )
        let protectedImage = ClipboardItem(
            content: "protected screenshot",
            kind: .image,
            containsSensitiveData: true,
            imageFileName: "protected.png",
            protectionState: .unlocked
        )

        #expect(MenuBarPopoverState.hidesSensitivePreviewContent(
            for: sensitiveImage,
            revealsSensitiveContent: false
        ))
        #expect(!MenuBarPopoverState.hidesSensitivePreviewContent(
            for: sensitiveImage,
            revealsSensitiveContent: true
        ))
        #expect(!MenuBarPopoverState.hidesSensitivePreviewContent(
            for: protectedImage,
            revealsSensitiveContent: false
        ))
    }

    @Test
    func shortcutRecorderSupportsKeyboardAndVoiceOverActivation() {
        let recorder = HotKeyRecorderNSView()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 80),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = recorder

        #expect(window.makeFirstResponder(recorder))
        recorder.keyDown(with: keyEvent(keyCode: UInt16(kVK_Space)))
        #expect(recorder.isRecording)

        _ = recorder.resignFirstResponder()
        #expect(!recorder.isRecording)
        #expect(recorder.accessibilityPerformPress())
        #expect(recorder.isRecording)
    }

    @Test
    func previewActionsAndLongContentRemainBounded() {
        let json = ClipboardItem(
            content: #"{"b":2,"a":1}"#,
            kind: .json
        )
        let actionIDs = MenuBarPopoverState.previewActions(for: json).map(\.id)

        #expect(actionIDs == ["copy", "format-json", "minify-json", "typescript"])
        #expect(actionIDs.count <= MenuBarPopoverState.previewActionLimit)

        let longContent = String(repeating: "line of content\n", count: 2_000)
        let longItem = ClipboardItem(content: longContent, kind: .text)
        let summary = TextPreview.summary(for: longItem)
        let preview = TextPreview.detailSnippet(
            for: longItem,
            revealsSensitiveContent: false,
            maxCharacters: TextPreview.initialDetailCharacterLimit
        )
        let manyLongItems = (0..<50).map { index in
            ClipboardItem(
                content: "\(index) \(longContent)",
                kind: .text,
                createdAt: Date(timeIntervalSince1970: Double(index))
            )
        }

        #expect(summary.count <= TextPreview.summaryCharacterLimit)
        #expect(!summary.contains("\n"))
        #expect(preview.text.count == TextPreview.initialDetailCharacterLimit)
        #expect(preview.isTruncated)
        #expect(
            MenuBarPopoverState.preferredSize(for: manyLongItems)
                == CGSize(width: 400, height: 450)
        )
    }

    @Test
    func bundledPluginActionAppearsInMenuBarPreviewActions() throws {
        let exampleURL = try #require(LocalActionPluginResources.examplePluginURL)
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.copyItem(
            at: exampleURL,
            to: directory.appendingPathComponent(exampleURL.lastPathComponent)
        )
        let catalog = LocalActionPluginLoader.load(from: directory)
        let item = ClipboardItem(content: "APP-42", kind: .text)

        let action = try #require(
            MenuBarPopoverState.previewActions(
                for: item,
                customActions: catalog.actions
            ).first { $0.id == "plugin-dev.pastepilot.example.issue-tools-copy-issue-url" }
        )

        #expect(action.title == "Copy Example Issue URL")
        #expect(action.preview == "https://issues.example/browse/APP-42")
    }

    @Test
    func filteringMatchesUserMetadataWithoutFullTextSearch() {
        let item = ClipboardItem(
            content: "ordinary body",
            kind: .text,
            userTitle: "Customer escalation",
            userNote: "Billing review",
            tags: ["customer", "urgent"]
        )
        let other = ClipboardItem(content: "unrelated", kind: .text)

        #expect(
            MenuBarPopoverState.filteredItems(
                from: [item, other],
                query: ClipboardSearchQuery("tag:urgent has:tag"),
                fullTextIDs: []
            ).map(\.id) == [item.id]
        )

        #expect(
            MenuBarPopoverState.filteredItems(
                from: [item, other],
                query: ClipboardSearchQuery("billing customer"),
                fullTextIDs: []
            ).map(\.id) == [item.id]
        )
    }

    @Test
    func builtInCollectionsResolveThroughSearchQueries() {
        let recent = ClipboardItem(
            content: "plain",
            kind: .text,
            createdAt: Date(timeIntervalSince1970: 4)
        )
        let pinned = ClipboardItem(
            content: "important",
            kind: .text,
            createdAt: Date(timeIntervalSince1970: 3),
            isPinned: true
        )
        let protected = ClipboardItem(
            content: "Protected item".localized,
            kind: .text,
            createdAt: Date(timeIntervalSince1970: 2),
            protectionState: .locked
        )
        let image = ClipboardItem(
            content: "screenshot",
            kind: .image,
            createdAt: Date(timeIntervalSince1970: 1),
            imageFileName: "screen.png"
        )
        let file = ClipboardItem(
            content: "/tmp/report.txt",
            kind: .file,
            createdAt: Date(timeIntervalSince1970: 0),
            filePaths: ["/tmp/report.txt"]
        )
        let items = [recent, pinned, protected, image, file]

        let collectionsByID = Dictionary(
            uniqueKeysWithValues: ClipboardSearchCollection
                .builtInCollections
                .map { ($0.id, $0) }
        )

        #expect(
            filteredIDs(for: collectionsByID["recent"]?.query, in: items) == [
                pinned.id,
                recent.id,
                protected.id,
                image.id,
                file.id
            ]
        )
        #expect(filteredIDs(for: collectionsByID["pinned"]?.query, in: items) == [pinned.id])
        #expect(
            filteredIDs(for: collectionsByID["protected"]?.query, in: items)
                == [protected.id]
        )
        #expect(filteredIDs(for: collectionsByID["images"]?.query, in: items) == [image.id])
        #expect(filteredIDs(for: collectionsByID["files"]?.query, in: items) == [file.id])
    }

    @Test
    func popoverKeyboardMonitorIgnoresTopLevelEditorsAndSheets() {
        let popoverWindow = NSWindow()
        let editorWindow = NSWindow()

        #expect(
            AppDelegate.shouldHandlePopoverKeyEvent(
                popoverIsShown: true,
                eventWindow: popoverWindow,
                popoverWindow: popoverWindow
            )
        )
        #expect(
            !AppDelegate.shouldHandlePopoverKeyEvent(
                popoverIsShown: true,
                eventWindow: editorWindow,
                popoverWindow: popoverWindow
            )
        )
        #expect(
            !AppDelegate.shouldHandlePopoverKeyEvent(
                popoverIsShown: false,
                eventWindow: popoverWindow,
                popoverWindow: popoverWindow
            )
        )

        popoverWindow.beginSheet(editorWindow)
        #expect(
            !AppDelegate.shouldHandlePopoverKeyEvent(
                popoverIsShown: true,
                eventWindow: popoverWindow,
                popoverWindow: popoverWindow
            )
        )
        popoverWindow.endSheet(editorWindow)
    }

    @Test
    func pinDeleteActionsNoticesAndRenderingStayConnected() throws {
        let defaultsName = "PastePilotPopoverTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defaults.removePersistentDomain(forName: defaultsName)
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let settings = AppSettings(defaults: defaults)

        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("PastePilotTests.\(UUID().uuidString)")
        )
        let store = ClipboardStore(
            pasteboard: pasteboard,
            settings: settings,
            dataDirectoryURL: directory,
            ocrService: StubOCRService(),
            logger: SilentPastePilotLogger()
        )
        let older = ClipboardItem(
            content: "alpha",
            kind: .text,
            createdAt: Date(timeIntervalSince1970: 1)
        )
        let newer = ClipboardItem(
            content: "beta",
            kind: .text,
            createdAt: Date(timeIntervalSince1970: 2)
        )
        store.items = [newer, older]

        let popover = makePopoverView(store: store, settings: settings)
        let renderedSize = fittingSize(for: popover.panelContent)

        #expect(abs(renderedSize.width - popover.preferredSize.width) < 1)
        #expect(abs(renderedSize.height - popover.preferredSize.height) < 1)

        store.togglePinned(older.id)
        #expect(
            MenuBarPopoverState.filteredItems(
                from: store.items,
                searchText: "",
                fullTextSearch: FullTextSearchState()
            ).map(\.id) == [older.id, newer.id]
        )

        let copyResult = ClipboardActionFactory.performResult(
            ClipboardActionFactory.copyAction(for: older),
            using: store
        )
        let notice = PastePilotNotice(copyResult.message)

        #expect(copyResult.didCopy)
        #expect(pasteboard.string(forType: .string) == "alpha")
        #expect(notice.message == "Copied: %@".localized("Copy Original".localized))
        #expect(notice.systemImage == "checkmark.circle.fill")

        store.delete(older.id)

        #expect(store.items.map(\.id) == [newer.id])
        store.flushHistoryWrites()
    }

    @Test
    func filterMemoInvalidatesWhenRevisionSearchOrFullTextStateChanges() {
        let first = ClipboardItem(content: "alpha note", kind: .text)
        let second = ClipboardItem(content: "beta note", kind: .text)
        let memo = MenuBarFilterMemo()
        var fullTextSearch = FullTextSearchState()

        let initial = memo.filteredItems(
            from: [first, second],
            revision: 1,
            searchText: "",
            fullTextSearch: fullTextSearch
        )
        #expect(initial.count == 2)

        let filtered = memo.filteredItems(
            from: [first, second],
            revision: 1,
            searchText: "alpha",
            fullTextSearch: fullTextSearch
        )
        #expect(filtered.map(\.id) == [first.id])

        let token = fullTextSearch.start(query: "alpha")
        fullTextSearch.finish(token: token, ids: [second.id])
        let withFullText = memo.filteredItems(
            from: [first, second],
            revision: 1,
            searchText: "alpha",
            fullTextSearch: fullTextSearch
        )
        #expect(Set(withFullText.map(\.id)) == [first.id, second.id])

        let updatedRevision = memo.filteredItems(
            from: [first],
            revision: 2,
            searchText: "",
            fullTextSearch: fullTextSearch
        )
        #expect(updatedRevision.map(\.id) == [first.id])
    }

    private func fittingSize<V: View>(for view: V) -> CGSize {
        let hostingView = NSHostingView(rootView: view)
        hostingView.layoutSubtreeIfNeeded()
        return hostingView.fittingSize
    }

    private func keyEvent(keyCode: UInt16) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: false,
            keyCode: keyCode
        )!
    }

    private func filteredIDs(
        for query: String?,
        in items: [ClipboardItem]
    ) -> [UUID] {
        MenuBarPopoverState.filteredItems(
            from: items,
            searchText: query ?? "",
            fullTextSearch: FullTextSearchState()
        ).map(\.id)
    }

    private func makePopoverView(
        store: ClipboardStore,
        settings: AppSettings
    ) -> MenuBarView {
        MenuBarView(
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
    }
}
