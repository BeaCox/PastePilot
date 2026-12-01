import SwiftUI
import PastePilotCore

enum PopoverKeyboardCommand {
    case moveUp
    case moveDown
    case copySelected
    case togglePreview
    case togglePinned
    case deleteSelected
    case focusSearch
    case clearSearch
    case clearUnpinned
    case performAction(Int)
    case close
    case dismissAll
}

struct MenuBarView: View {
    @ObservedObject var store: ClipboardStore
    @ObservedObject var settings: AppSettings
    @ObservedObject var pasteStack: PasteStackController
    let openSettings: @MainActor () -> Void
    let openAbout: @MainActor () -> Void
    let checkForUpdates: @MainActor () -> Void
    let quit: @MainActor () -> Void
    let closePopover: @MainActor () -> Void
    let pasteAfterCopying: @MainActor () -> PasteShortcutService.Result
    let showAccessibilityRequired: @MainActor () -> Void
    let resize: @MainActor (CGSize) -> Void
    @State var searchText = ""
    @State var selectedID: UUID?
    @State var previewedID: UUID?
    @State var notice: PastePilotNotice?
    @State var needsScrollToSelection = false
    @State var showsClearConfirmation = false
    @State var showsPasteStackReorder = false
    @State var showsPinnedItemsReorder = false
    @State var showsSavedSearchEditor = false
    @State var savedSearchName = ""
    @State var savedSearchQuery = ""
    @State var editingMetadataItemID: UUID?
    @State var metadataTitle = ""
    @State var metadataNote = ""
    @State var metadataTags = ""
    @State var interactionState = MenuBarInteractionState()
    @State var historyItemFrameStore = HistoryItemFrameStore()
    @State var filterMemo = MenuBarFilterMemo()
    @State var previewClosesInstantly = false
    @FocusState var searchFocused: Bool

    var filteredItems: [ClipboardItem] {
        filterMemo.filteredItems(
            from: store.items,
            revision: store.itemsRevision,
            searchText: searchText,
            fullTextSearch: interactionState.fullTextSearch
        )
    }

    func shortSearchMatches(_ item: ClipboardItem, query: ClipboardSearchQuery) -> Bool {
        MenuBarPopoverState.shortSearchMatches(item, query: query)
    }

    var selectedItem: ClipboardItem? {
        MenuBarPopoverState.selectedItem(
            in: filteredItems,
            selectedID: selectedID
        )
    }

    var previewedItem: ClipboardItem? {
        MenuBarPopoverState.previewedItem(
            in: store.items,
            previewedID: previewedID
        )
    }

    var pasteStackItemsInOrder: [ClipboardItem] {
        let itemsByID = Dictionary(uniqueKeysWithValues: store.items.map { ($0.id, $0) })
        return pasteStack.itemIDs.compactMap { itemsByID[$0] }
    }

    var pinnedItemsInOrder: [ClipboardItem] {
        ClipboardHistoryOrdering.pinnedItems(store.items)
    }

    var listPreferredHeight: CGFloat {
        MenuBarPopoverState.preferredHeight(for: filteredItems)
    }

    var preferredSize: CGSize {
        MenuBarPopoverState.preferredSize(for: filteredItems)
    }

    var body: some View {
        notificationHandlingPanel
            .onExitCommand(perform: handleExitCommand)
    }

}
