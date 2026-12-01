import SwiftUI

enum HistoryListCoordinateSpace {
    static let name = "PastePilotHistoryList"
}

struct HistoryItemFramePreferenceKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]

    static func reduce(
        value: inout [UUID: CGRect],
        nextValue: () -> [UUID: CGRect]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

@MainActor
final class HistoryItemFrameStore {
    private var frames: [UUID: CGRect] = [:]
    var onUpdate: (() -> Void)?

    func frame(for id: UUID?) -> CGRect? {
        guard let id else { return nil }
        return frames[id]
    }

    func update(_ nextFrames: [UUID: CGRect]) {
        guard frames != nextFrames else { return }
        frames = nextFrames
        onUpdate?()
    }

    func clear() {
        frames.removeAll(keepingCapacity: false)
    }
}

struct StablePopover<Content: View>: NSViewRepresentable {
    let isPresented: Bool
    let previewedID: UUID?
    let frameStore: HistoryItemFrameStore
    var instantClose: Bool = false
    var animationEnabled: Bool = true
    @ViewBuilder let content: () -> Content

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { FlippedAnchorView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        if isPresented {
            if coordinator.popover == nil {
                let popover = NSPopover()
                popover.behavior = .applicationDefined
                coordinator.popover = popover
            }
            coordinator.popover?.animates = animationEnabled
            if let hosting = coordinator.hosting {
                hosting.rootView = content()
            } else {
                let hosting = NSHostingController(rootView: content())
                hosting.sizingOptions = .preferredContentSize
                coordinator.hosting = hosting
                coordinator.popover?.contentViewController = hosting
            }
            coordinator.anchorView = nsView
            coordinator.frameStore = frameStore
            coordinator.previewedID = previewedID
            frameStore.onUpdate = { [weak coordinator] in
                coordinator?.repositionIfShown()
            }
            guard nsView.window != nil else { return }

            let positioningRect = Self.resolvedAnchorRect(
                for: frameStore.frame(for: previewedID),
                in: nsView
            )
            if coordinator.popover?.isShown == true {
                if coordinator.popover?.positioningRect != positioningRect {
                    coordinator.popover?.positioningRect = positioningRect
                }
            } else {
                coordinator.popover?.show(
                    relativeTo: positioningRect,
                    of: nsView,
                    preferredEdge: preferredEdge(
                        for: positioningRect,
                        in: nsView,
                        contentWidth: coordinator.hosting?.preferredContentSize.width ?? 340
                    )
                )
            }
        } else {
            // When the panel is being dismissed (e.g. the user clicked another
            // app), close without animation so the preview vanishes together
            // with the panel. Otherwise honor the user's animation preference.
            coordinator.close(animationEnabled: animationEnabled, instantClose: instantClose)
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        // The host view only tears down when the whole panel is closing, so the
        // preview must vanish instantly alongside it rather than animate out.
        coordinator.close(animationEnabled: false, instantClose: true)
    }

    fileprivate static func resolvedAnchorRect(
        for anchorRect: CGRect?,
        in view: NSView
    ) -> NSRect {
        guard let anchorRect else { return view.bounds }

        let visibleRect = anchorRect.intersection(view.bounds)
        guard !visibleRect.isNull, visibleRect.height > 0 else {
            return view.bounds
        }
        return visibleRect
    }

    private func preferredEdge(
        for anchorRect: NSRect,
        in view: NSView,
        contentWidth: CGFloat
    ) -> NSRectEdge {
        guard let window = view.window,
              let screen = window.screen else {
            return .maxX
        }

        let anchorInWindow = view.convert(anchorRect, to: nil)
        let anchorOnScreen = window.convertToScreen(anchorInWindow)
        let visibleFrame = screen.visibleFrame
        let requiredWidth = contentWidth + 24
        let leftSpace = anchorOnScreen.minX - visibleFrame.minX
        let rightSpace = visibleFrame.maxX - anchorOnScreen.maxX

        if leftSpace >= requiredWidth, leftSpace >= rightSpace {
            return .minX
        }
        return .maxX
    }

    @MainActor
    final class Coordinator {
        var popover: NSPopover?
        var hosting: NSHostingController<Content>?
        weak var anchorView: NSView?
        weak var frameStore: HistoryItemFrameStore?
        var previewedID: UUID?

        func repositionIfShown() {
            guard let popover, popover.isShown,
                  let anchorView, anchorView.window != nil else {
                return
            }
            let positioningRect = StablePopover.resolvedAnchorRect(
                for: frameStore?.frame(for: previewedID),
                in: anchorView
            )
            if popover.positioningRect != positioningRect {
                popover.positioningRect = positioningRect
            }
        }

        func close(animationEnabled: Bool, instantClose: Bool) {
            frameStore?.onUpdate = nil
            frameStore = nil
            anchorView = nil
            previewedID = nil
            popover?.animates = animationEnabled && !instantClose
            popover?.close()
            popover?.contentViewController = nil
            hosting = nil
            popover = nil
        }
    }
}

private final class FlippedAnchorView: NSView {
    override var isFlipped: Bool { true }
}
