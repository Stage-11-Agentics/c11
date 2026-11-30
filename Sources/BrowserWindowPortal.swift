import AppKit
import Bonsplit
import Combine
import ObjectiveC
import SwiftUI
import WebKit

private var cmuxWindowBrowserPortalKey: UInt8 = 0
private var cmuxWindowBrowserPortalCloseObserverKey: UInt8 = 0
private var cmuxBrowserSearchOverlayPanelIdAssociationKey: UInt8 = 0
private var cmuxBrowserPortalNeedsRenderingStateReattachKey: UInt8 = 0
private var cmuxBrowserPortalKeepLiveKey: UInt8 = 0

extension WKWebView {
    /// Per-panel keep-live (C11-324). While set, the portal keeps this web view
    /// in-window and unhidden, parked outside the host bounds, when its workspace
    /// is hidden, so WebKit reports the page visible and timers, media and rAF run.
    /// Stored on the web view so a portal rebind or window move cannot lose it.
    var isKeepLive: Bool {
        get { (objc_getAssociatedObject(self, &cmuxBrowserPortalKeepLiveKey) as? NSNumber)?.boolValue ?? false }
        set {
            objc_setAssociatedObject(
                self,
                &cmuxBrowserPortalKeepLiveKey,
                newValue ? NSNumber(value: true) : nil,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
    }
}

#if DEBUG
private func browserPortalDebugToken(_ view: NSView?) -> String {
    guard let view else { return "nil" }
    let ptr = Unmanaged.passUnretained(view).toOpaque()
    return String(describing: ptr)
}

private func browserPortalDebugFrame(_ rect: NSRect) -> String {
    String(format: "%.1f,%.1f %.1fx%.1f", rect.origin.x, rect.origin.y, rect.size.width, rect.size.height)
}
#endif

private extension NSObject {
    @discardableResult
    func browserPortalCallVoidIfAvailable(_ rawSelector: String) -> Bool {
        let selector = NSSelectorFromString(rawSelector)
        guard responds(to: selector) else { return false }
        typealias Fn = @convention(c) (AnyObject, Selector) -> Void
        let fn = unsafeBitCast(method(for: selector), to: Fn.self)
        fn(self, selector)
        return true
    }
}

private extension NSResponder {
    var browserPortalOwningView: NSView? {
        if let editor = self as? NSTextView,
           editor.isFieldEditor,
           let editedView = editor.delegate as? NSView {
            return editedView
        }
        return self as? NSView
    }
}

private extension WKWebView {
    private var browserPortalNeedsRenderingStateReattach: Bool {
        get {
            (objc_getAssociatedObject(self, &cmuxBrowserPortalNeedsRenderingStateReattachKey) as? NSNumber)?
                .boolValue ?? false
        }
        set {
            objc_setAssociatedObject(
                self,
                &cmuxBrowserPortalNeedsRenderingStateReattachKey,
                NSNumber(value: newValue),
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
    }

    func browserPortalNotifyHidden(reason: String) {
        browserPortalNeedsRenderingStateReattach = true
        let firedSelectors = ["viewDidHide", "_exitInWindow"].filter {
            browserPortalCallVoidIfAvailable($0)
        }
#if DEBUG
        if !firedSelectors.isEmpty {
            dlog(
                "browser.portal.webview.hidden web=\(browserPortalDebugToken(self)) " +
                "reason=\(reason) selectors=\(firedSelectors.joined(separator: ","))"
            )
        }
#endif
    }

    func browserPortalReattachRenderingState(reason: String) {
        guard browserPortalNeedsRenderingStateReattach else { return }
        guard window != nil else { return }
        browserPortalNeedsRenderingStateReattach = false

        let firedSelectors = [
            "viewDidUnhide",
            "_enterInWindow",
            "_endDeferringViewInWindowChangesSync",
        ].filter {
            browserPortalCallVoidIfAvailable($0)
        }

        if let scrollView = enclosingScrollView {
            scrollView.needsLayout = true
            scrollView.needsDisplay = true
            scrollView.setNeedsDisplay(scrollView.bounds)
            scrollView.contentView.needsLayout = true
            scrollView.contentView.needsDisplay = true
        }

        needsLayout = true
        needsDisplay = true
        setNeedsDisplay(bounds)

#if DEBUG
        if !firedSelectors.isEmpty {
            dlog(
                "browser.portal.webview.reattach web=\(browserPortalDebugToken(self)) " +
                "reason=\(reason) selectors=\(firedSelectors.joined(separator: ",")) " +
                "frame=\(browserPortalDebugFrame(frame))"
            )
        }
#endif
    }
}

enum HostedInspectorDockSide {
    case leading
    case trailing

    static func resolve(
        pageFrame: NSRect,
        inspectorFrame: NSRect,
        epsilon: CGFloat = 1
    ) -> Self? {
        if pageFrame.maxX <= inspectorFrame.minX + epsilon {
            return .trailing
        }
        if inspectorFrame.maxX <= pageFrame.minX + epsilon {
            return .leading
        }
        return nil
    }

    func dividerX(pageFrame: NSRect, inspectorFrame: NSRect) -> CGFloat {
        switch self {
        case .leading:
            return inspectorFrame.maxX
        case .trailing:
            return inspectorFrame.minX
        }
    }

    func dividerHitRect(
        in bounds: NSRect,
        pageFrame: NSRect,
        inspectorFrame: NSRect,
        expansion: CGFloat
    ) -> NSRect {
        return NSRect(
            x: dividerX(pageFrame: pageFrame, inspectorFrame: inspectorFrame) - expansion,
            y: bounds.minY,
            width: expansion * 2,
            height: max(0, bounds.height)
        )
    }

    func clampedDividerX(
        _ proposedDividerX: CGFloat,
        containerBounds: NSRect,
        pageFrame: NSRect,
        minimumInspectorWidth: CGFloat
    ) -> CGFloat {
        switch self {
        case .leading:
            let minDividerX = min(containerBounds.maxX, containerBounds.minX + minimumInspectorWidth)
            let maxDividerX = max(minDividerX, min(containerBounds.maxX, pageFrame.maxX))
            return max(minDividerX, min(maxDividerX, proposedDividerX))
        case .trailing:
            let minDividerX = max(containerBounds.minX, pageFrame.minX)
            let maxDividerX = max(minDividerX, containerBounds.maxX - minimumInspectorWidth)
            return max(minDividerX, min(maxDividerX, proposedDividerX))
        }
    }

    func inspectorWidth(forDividerX dividerX: CGFloat, in containerBounds: NSRect) -> CGFloat {
        switch self {
        case .leading:
            return max(0, dividerX - containerBounds.minX)
        case .trailing:
            return max(0, containerBounds.maxX - dividerX)
        }
    }

    func resizedFrames(
        preferredWidth: CGFloat,
        in containerBounds: NSRect,
        pageFrame: NSRect,
        inspectorFrame: NSRect,
        minimumInspectorWidth: CGFloat
    ) -> (pageFrame: NSRect, inspectorFrame: NSRect) {
        let normalizedMinY = containerBounds.minY
        let normalizedHeight = max(0, containerBounds.height)

        switch self {
        case .leading:
            let maximumInspectorWidth = max(0, containerBounds.width)
            let clampedMinimumInspectorWidth = min(maximumInspectorWidth, max(0, minimumInspectorWidth))
            let clampedInspectorWidth = min(
                maximumInspectorWidth,
                max(clampedMinimumInspectorWidth, preferredWidth)
            )
            let dividerX = min(containerBounds.maxX, containerBounds.minX + clampedInspectorWidth)

            var nextPageFrame = pageFrame
            nextPageFrame.origin.x = dividerX
            nextPageFrame.origin.y = normalizedMinY
            nextPageFrame.size.width = max(0, containerBounds.maxX - dividerX)
            nextPageFrame.size.height = normalizedHeight

            var nextInspectorFrame = inspectorFrame
            nextInspectorFrame.origin.x = containerBounds.minX
            nextInspectorFrame.origin.y = normalizedMinY
            nextInspectorFrame.size.width = max(0, dividerX - containerBounds.minX)
            nextInspectorFrame.size.height = normalizedHeight
            return (pageFrame: nextPageFrame, inspectorFrame: nextInspectorFrame)

        case .trailing:
            let maximumInspectorWidth = max(0, containerBounds.width)
            let clampedMinimumInspectorWidth = min(maximumInspectorWidth, max(0, minimumInspectorWidth))
            let clampedInspectorWidth = min(
                maximumInspectorWidth,
                max(clampedMinimumInspectorWidth, preferredWidth)
            )
            let dividerX = max(containerBounds.minX, containerBounds.maxX - clampedInspectorWidth)

            var nextPageFrame = pageFrame
            nextPageFrame.origin.x = containerBounds.minX
            nextPageFrame.origin.y = normalizedMinY
            nextPageFrame.size.width = max(0, dividerX - containerBounds.minX)
            nextPageFrame.size.height = normalizedHeight

            var nextInspectorFrame = inspectorFrame
            nextInspectorFrame.origin.x = dividerX
            nextInspectorFrame.origin.y = normalizedMinY
            nextInspectorFrame.size.width = max(0, containerBounds.maxX - dividerX)
            nextInspectorFrame.size.height = normalizedHeight
            return (pageFrame: nextPageFrame, inspectorFrame: nextInspectorFrame)
        }
    }
}

final class WindowBrowserHostView: NSView {
    private struct DividerRegion {
        let rectInWindow: NSRect
        let isVertical: Bool
    }

    private struct DividerHit {
        let kind: DividerCursorKind
        let isInHostedContent: Bool
    }

    private struct HostedInspectorDividerHit {
        let slotView: WindowBrowserSlotView
        let containerView: NSView
        let pageView: NSView
        let inspectorView: NSView
        let dockSide: HostedInspectorDockSide
    }

    private struct HostedInspectorDividerDragState {
        let slotView: WindowBrowserSlotView
        let containerView: NSView
        let pageView: NSView
        let inspectorView: NSView
        let dockSide: HostedInspectorDockSide
        let initialWindowX: CGFloat
        let initialPageFrame: NSRect
        let initialInspectorFrame: NSRect
    }

    private enum DividerCursorKind: Equatable {
        case vertical
        case horizontal

        var cursor: NSCursor {
            switch self {
            case .vertical: return .resizeLeftRight
            case .horizontal: return .resizeUpDown
            }
        }
    }

    override var isOpaque: Bool { false }
    private static let sidebarLeadingEdgeEpsilon: CGFloat = 1
    private static let minimumVisibleLeadingContentWidth: CGFloat = 24
    private static let hostedInspectorDividerHitExpansion: CGFloat = 6
    private static let minimumHostedInspectorWidth: CGFloat = 120
    private var cachedSidebarDividerX: CGFloat?
    private var sidebarDividerMissCount = 0
    private var trackingArea: NSTrackingArea?

    // Per-slot cache of the resolved hosted-inspector divider candidate.
    // hostedInspectorDividerHit(at:) runs from hitTest on every pointer event;
    // without the cache it re-walks the slot's entire descendant tree each time
    // (20-50+ views with DevTools attached). A `hit: nil` entry is a cached
    // negative ("scanned, no inspector here") — the common case for slots
    // without DevTools. Entries are invalidated on slot hierarchy changes
    // (didAddSubview/willRemoveSubview — docked DevTools attach as direct slot
    // children), slot layout, and the reapply paths, and positive hits are
    // cheaply revalidated before use.
    private struct HostedInspectorCandidateCacheEntry {
        weak var slotView: WindowBrowserSlotView?
        var hit: HostedInspectorDividerHit?
    }

    private var hostedInspectorCandidateCache: [ObjectIdentifier: HostedInspectorCandidateCacheEntry] = [:]

    fileprivate func invalidateHostedInspectorCandidateCache(for slot: WindowBrowserSlotView) {
        hostedInspectorCandidateCache.removeValue(forKey: ObjectIdentifier(slot))
    }

    private func cachedHostedInspectorDividerCandidate(in slot: WindowBrowserSlotView) -> HostedInspectorDividerHit? {
        let key = ObjectIdentifier(slot)
        if let entry = hostedInspectorCandidateCache[key], entry.slotView === slot {
            if let hit = entry.hit {
                if Self.isHostedInspectorDividerHitStillValid(hit) {
                    return hit
                }
                // Stale positive: fall through to a fresh scan.
            } else {
                return nil
            }
        }
        let hit = hostedInspectorDividerCandidate(in: slot)
        hostedInspectorCandidateCache[key] = HostedInspectorCandidateCacheEntry(slotView: slot, hit: hit)
        return hit
    }

    private static func isHostedInspectorDividerHitStillValid(_ hit: HostedInspectorDividerHit) -> Bool {
        hit.inspectorView.window != nil &&
            hit.pageView.window != nil &&
            hit.inspectorView.isDescendant(of: hit.slotView) &&
            hit.pageView.isDescendant(of: hit.slotView) &&
            hit.pageView.superview === hit.containerView &&
            hit.inspectorView.superview != nil &&
            isVisibleHostedInspectorCandidate(hit.inspectorView)
    }
    private var activeDividerCursorKind: DividerCursorKind?
    private var hostedInspectorDividerDrag: HostedInspectorDividerDragState?
    private var lastHostedInspectorLayoutBoundsSize: NSSize?

    deinit {
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        clearActiveDividerCursor(restoreArrow: false)
    }

#if DEBUG
    private static func shouldLogPointerEvent(_ event: NSEvent?) -> Bool {
        switch event?.type {
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp:
            return true
        default:
            return false
        }
    }

    private func debugLogPointerRouting(
        stage: String,
        point: NSPoint,
        titlebarPassThrough: Bool,
        sidebarPassThrough: Bool,
        dividerHit: DividerHit?,
        hitView: NSView?
    ) {
        let event = NSApp.currentEvent
        guard Self.shouldLogPointerEvent(event) else { return }

        let hitDesc: String = {
            guard let hitView else { return "nil" }
            return "\(type(of: hitView))@\(browserPortalDebugToken(hitView))"
        }()
        let dividerDesc: String = {
            guard let dividerHit else { return "nil" }
            let kind = dividerHit.kind == .vertical ? "vertical" : "horizontal"
            return "kind=\(kind),hosted=\(dividerHit.isInHostedContent ? 1 : 0)"
        }()
        let windowPoint = convert(point, to: nil)
        dlog(
            "browser.portal.pointer stage=\(stage) event=\(String(describing: event?.type)) " +
            "host=\(browserPortalDebugToken(self)) point=\(browserPortalDebugFrame(NSRect(origin: point, size: .zero))) " +
            "windowPoint=\(browserPortalDebugFrame(NSRect(origin: windowPoint, size: .zero))) " +
            "titlebar=\(titlebarPassThrough ? 1 : 0) sidebar=\(sidebarPassThrough ? 1 : 0) " +
            "divider=\(dividerDesc) hit=\(hitDesc)"
        )
    }
#endif

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            clearActiveDividerCursor(restoreArrow: false)
        }
        window?.invalidateCursorRects(for: self)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        window?.invalidateCursorRects(for: self)
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        window?.invalidateCursorRects(for: self)
    }

    override func layout() {
        super.layout()
        if let previousSize = lastHostedInspectorLayoutBoundsSize,
           Self.sizeApproximatelyEqual(previousSize, bounds.size, epsilon: 0.5) {
            return
        }
        lastHostedInspectorLayoutBoundsSize = bounds.size
        reapplyHostedInspectorDividersIfNeeded(reason: "host.layout")
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        guard let slot = subview as? WindowBrowserSlotView else { return }
        slot.onHostedInspectorLayout = { [weak self] slotView in
            self?.reapplyHostedInspectorDividerIfNeeded(in: slotView, reason: "slot.layout")
        }
        // Docked DevTools attach/detach lands as a direct subview change on the
        // slot (the page web view is pinned straight to it). Drop the slot's
        // cached divider candidate so the next hit test rescans.
        slot.onHierarchyChanged = { [weak self] slotView in
            self?.invalidateHostedInspectorCandidateCache(for: slotView)
        }
        invalidateHostedInspectorCandidateCache(for: slot)
    }

    override func willRemoveSubview(_ subview: NSView) {
        if let slot = subview as? WindowBrowserSlotView {
            slot.onHostedInspectorLayout = nil
            slot.onHierarchyChanged = nil
            invalidateHostedInspectorCandidateCache(for: slot)
        }
        super.willRemoveSubview(subview)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard let rootView = dividerSearchRootView() else { return }
        var regions: [DividerRegion] = []
        Self.collectSplitDividerRegions(in: rootView, into: &regions)
        let expansion: CGFloat = 4
        for region in regions {
            var rectInHost = convert(region.rectInWindow, from: nil)
            rectInHost = rectInHost.insetBy(
                dx: region.isVertical ? -expansion : 0,
                dy: region.isVertical ? 0 : -expansion
            )
            let clipped = rectInHost.intersection(bounds)
            guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { continue }
            addCursorRect(clipped, cursor: region.isVertical ? .resizeLeftRight : .resizeUpDown)
        }
    }

    override func updateTrackingAreas() {
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let options: NSTrackingArea.Options = [
            .inVisibleRect,
            .activeAlways,
            .cursorUpdate,
            .mouseMoved,
            .mouseEnteredAndExited,
            .enabledDuringMouseDrag,
        ]
        let next = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        addTrackingArea(next)
        trackingArea = next
        super.updateTrackingAreas()
    }

    override func cursorUpdate(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        updateDividerCursor(at: point)
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        updateDividerCursor(at: point)
    }

    override func mouseExited(with event: NSEvent) {
        clearActiveDividerCursor(restoreArrow: true)
    }

    // Called on every event, including keyboard. Divider scans, cursor updates,
    // and pass-through routing are pointer-only; keep the non-pointer path
    // minimal. Do not add work outside the isPointerEvent guard.
    // (Mirrors WindowTerminalHostView.hitTest.)
    override func hitTest(_ point: NSPoint) -> NSView? {
        let isPointerEvent: Bool
        switch NSApp.currentEvent?.type {
        case .mouseMoved, .mouseEntered, .mouseExited,
             .leftMouseDown, .leftMouseUp, .leftMouseDragged,
             .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged,
             .scrollWheel, .cursorUpdate:
            isPointerEvent = true
        default:
            isPointerEvent = false
        }
        guard isPointerEvent else {
            // Non-pointer event: skip divider/drag routing, just do standard hit testing.
            let hitView = super.hitTest(point)
            return hitView === self ? nil : hitView
        }

        let dividerHit = splitDividerHit(at: point)
        let hostedInspectorHit = dividerHit == nil ? hostedInspectorDividerHit(at: point) : nil
        updateDividerCursor(at: point, resolvedDividerHit: dividerHit, resolvedHostedInspectorHit: hostedInspectorHit)

        let titlebarPassThrough = shouldPassThroughToTitlebar(at: point)
        let sidebarPassThrough = shouldPassThroughToSidebarResizer(
            at: point,
            dividerHit: dividerHit,
            hostedInspectorHit: hostedInspectorHit
        )
        let splitPassThrough = dividerHit.map { !$0.isInHostedContent } ?? false

        if titlebarPassThrough {
#if DEBUG
            debugLogPointerRouting(
                stage: "hitTest.titlebarPass",
                point: point,
                titlebarPassThrough: true,
                sidebarPassThrough: sidebarPassThrough,
                dividerHit: dividerHit,
                hitView: nil
            )
#endif
            return nil
        }
        if sidebarPassThrough {
#if DEBUG
            debugLogPointerRouting(
                stage: "hitTest.sidebarPass",
                point: point,
                titlebarPassThrough: false,
                sidebarPassThrough: true,
                dividerHit: dividerHit,
                hitView: nil
            )
#endif
            return nil
        }
        if splitPassThrough {
#if DEBUG
            debugLogPointerRouting(
                stage: "hitTest.splitPass",
                point: point,
                titlebarPassThrough: false,
                sidebarPassThrough: false,
                dividerHit: dividerHit,
                hitView: nil
            )
#endif
            return nil
        }
        // Mirror terminal portal routing: while tab-reorder drags are active,
        // pass through to SwiftUI drop targets behind the portal host.
        // Browser hover routing also arrives as cursor/enter events and may not
        // report a pressed-button state, so include that path here.
        if Self.shouldPassThroughToDragTargets(
            pasteboardTypes: NSPasteboard(name: .drag).types,
            eventType: NSApp.currentEvent?.type
        ) {
            return nil
        }

        if let hostedInspectorHit {
            if let nativeHit = nativeHostedInspectorHit(at: point, hostedInspectorHit: hostedInspectorHit) {
#if DEBUG
                debugLogPointerRouting(
                    stage: "hitTest.hostedInspectorNative",
                    point: point,
                    titlebarPassThrough: false,
                    sidebarPassThrough: false,
                    dividerHit: DividerHit(kind: .vertical, isInHostedContent: true),
                    hitView: nativeHit
                )
#endif
                return nativeHit
            }
#if DEBUG
            debugLogPointerRouting(
                stage: "hitTest.hostedInspectorManual",
                point: point,
                titlebarPassThrough: false,
                sidebarPassThrough: false,
                dividerHit: DividerHit(kind: .vertical, isInHostedContent: true),
                hitView: hostedInspectorHit.inspectorView
            )
#endif
            return self
        }
        let hitView = super.hitTest(point)
#if DEBUG
        debugLogPointerRouting(
            stage: "hitTest.result",
            point: point,
            titlebarPassThrough: false,
            sidebarPassThrough: false,
            dividerHit: dividerHit,
            hitView: hitView === self ? nil : hitView
        )
#endif
        return hitView === self ? nil : hitView
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let hostedInspectorHit = hostedInspectorDividerHit(at: point) else {
            super.mouseDown(with: event)
            return
        }

        hostedInspectorHit.slotView.isHostedInspectorDividerDragActive = true
        hostedInspectorDividerDrag = HostedInspectorDividerDragState(
            slotView: hostedInspectorHit.slotView,
            containerView: hostedInspectorHit.containerView,
            pageView: hostedInspectorHit.pageView,
            inspectorView: hostedInspectorHit.inspectorView,
            dockSide: hostedInspectorHit.dockSide,
            initialWindowX: event.locationInWindow.x,
            initialPageFrame: hostedInspectorHit.pageView.frame,
            initialInspectorFrame: hostedInspectorHit.inspectorView.frame
        )
#if DEBUG
        dlog(
            "browser.portal.manualInspectorDrag stage=start slot=\(browserPortalDebugToken(hostedInspectorHit.slotView)) " +
            "page=\(browserPortalDebugToken(hostedInspectorHit.pageView)) " +
            "inspector=\(browserPortalDebugToken(hostedInspectorHit.inspectorView)) " +
            "pageFrame=\(browserPortalDebugFrame(hostedInspectorHit.pageView.frame)) " +
            "inspectorFrame=\(browserPortalDebugFrame(hostedInspectorHit.inspectorView.frame))"
        )
#endif
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragState = hostedInspectorDividerDrag else {
            super.mouseDragged(with: event)
            return
        }
        guard dragState.slotView.window === window else {
            dragState.slotView.isHostedInspectorDividerDragActive = false
            hostedInspectorDividerDrag = nil
            super.mouseDragged(with: event)
            return
        }

        let containerBounds = dragState.containerView.bounds
        let minimumInspectorWidth = min(
            Self.minimumHostedInspectorWidth,
            max(60, dragState.initialInspectorFrame.width)
        )
        let initialDividerX = dragState.dockSide.dividerX(
            pageFrame: dragState.initialPageFrame,
            inspectorFrame: dragState.initialInspectorFrame
        )
        let proposedDividerX = initialDividerX + (event.locationInWindow.x - dragState.initialWindowX)
        let clampedDividerX = dragState.dockSide.clampedDividerX(
            proposedDividerX,
            containerBounds: containerBounds,
            pageFrame: dragState.initialPageFrame,
            minimumInspectorWidth: minimumInspectorWidth
        )
        let inspectorWidth = dragState.dockSide.inspectorWidth(
            forDividerX: clampedDividerX,
            in: containerBounds
        )

        dragState.slotView.recordPreferredHostedInspectorWidth(inspectorWidth, containerBounds: containerBounds)
        let appliedFrames = applyHostedInspectorDividerWidth(
            inspectorWidth,
            to: HostedInspectorDividerHit(
                slotView: dragState.slotView,
                containerView: dragState.containerView,
                pageView: dragState.pageView,
                inspectorView: dragState.inspectorView,
                dockSide: dragState.dockSide
            ),
            minimumInspectorWidth: Self.minimumHostedInspectorWidth,
            reason: "drag"
        )
        updateDividerCursor(
            at: convert(event.locationInWindow, from: nil),
            resolvedDividerHit: nil,
            resolvedHostedInspectorHit: HostedInspectorDividerHit(
                slotView: dragState.slotView,
                containerView: dragState.containerView,
                pageView: dragState.pageView,
                inspectorView: dragState.inspectorView,
                dockSide: dragState.dockSide
            )
        )
#if DEBUG
        dlog(
            "browser.portal.manualInspectorDrag stage=update slot=\(browserPortalDebugToken(dragState.slotView)) " +
            "dividerX=\(String(format: "%.1f", clampedDividerX)) " +
            "pageFrame=\(browserPortalDebugFrame(appliedFrames.pageFrame)) " +
            "inspectorFrame=\(browserPortalDebugFrame(appliedFrames.inspectorFrame))"
        )
#endif
    }

    override func mouseUp(with event: NSEvent) {
        if let dragState = hostedInspectorDividerDrag {
            dragState.slotView.isHostedInspectorDividerDragActive = false
#if DEBUG
            dlog(
                "browser.portal.manualInspectorDrag stage=end slot=\(browserPortalDebugToken(dragState.slotView)) " +
                "pageFrame=\(browserPortalDebugFrame(dragState.pageView.frame)) " +
                "inspectorFrame=\(browserPortalDebugFrame(dragState.inspectorView.frame))"
            )
#endif
            scheduleHostedInspectorDividerReapply(in: dragState.slotView, reason: "dragEndAsync")
        }
        hostedInspectorDividerDrag = nil
        updateDividerCursor(at: convert(event.locationInWindow, from: nil))
        super.mouseUp(with: event)
    }

    private func shouldPassThroughToTitlebar(at point: NSPoint) -> Bool {
        guard let window else { return false }
        // Window-level portal hosts sit above SwiftUI content. Never intercept
        // hits that land in native titlebar space or the custom titlebar strip
        // we reserve directly under it for window drag/double-click behaviors.
        let windowPoint = convert(point, to: nil)
        let nativeTitlebarHeight = window.frame.height - window.contentLayoutRect.height
        let customTitlebarBandHeight = max(28, min(72, nativeTitlebarHeight))
        let interactionBandMinY = window.contentLayoutRect.maxY - customTitlebarBandHeight - 0.5
        return windowPoint.y >= interactionBandMinY
    }

    private func shouldPassThroughToSidebarResizer(at point: NSPoint) -> Bool {
        let dividerHit = splitDividerHit(at: point)
        let hostedInspectorHit = dividerHit == nil ? hostedInspectorDividerHit(at: point) : nil
        return shouldPassThroughToSidebarResizer(
            at: point,
            dividerHit: dividerHit,
            hostedInspectorHit: hostedInspectorHit
        )
    }

    private func shouldPassThroughToSidebarResizer(
        at point: NSPoint,
        dividerHit: DividerHit?,
        hostedInspectorHit: HostedInspectorDividerHit? = nil
    ) -> Bool {
        // If WebKit has a hosted vertical inspector split collapsed to the pane edge,
        // prefer that divider over the app/sidebar resize hit zone.
        if let dividerHit,
           dividerHit.isInHostedContent,
           dividerHit.kind == .vertical {
            return false
        }
        if hostedInspectorHit != nil {
            return false
        }

        // Browser portal host sits above SwiftUI content. Allow pointer/mouse events
        // to reach the SwiftUI sidebar divider resizer zone.
        let visibleSlots = subviews.compactMap { $0 as? WindowBrowserSlotView }
            .filter { !$0.isHidden && $0.window != nil && $0.frame.width > 1 && $0.frame.height > 1 }

        // If content is flush to the leading edge, sidebar is effectively hidden.
        // In that state, treating any internal split edge as a sidebar divider
        // steals split-divider cursor/drag behavior.
        let hasLeadingContent = visibleSlots.contains {
            $0.frame.minX <= Self.sidebarLeadingEdgeEpsilon
                && $0.frame.maxX > Self.minimumVisibleLeadingContentWidth
        }
        if hasLeadingContent {
            if cachedSidebarDividerX != nil {
                sidebarDividerMissCount += 1
                if sidebarDividerMissCount >= 2 {
                    cachedSidebarDividerX = nil
                    sidebarDividerMissCount = 0
                }
            }
            return false
        }

        // Ignore transient 0-origin slots during layout churn and preserve the last
        // known-good divider edge.
        let dividerCandidates = visibleSlots
            .map(\.frame.minX)
            .filter { $0 > Self.sidebarLeadingEdgeEpsilon }
        if let leftMostEdge = dividerCandidates.min() {
            cachedSidebarDividerX = leftMostEdge
            sidebarDividerMissCount = 0
        } else if cachedSidebarDividerX != nil {
            // Keep cache briefly for layout churn, but clear if we miss repeatedly
            // so stale divider positions don't steal pointer routing.
            sidebarDividerMissCount += 1
            if sidebarDividerMissCount >= 4 {
                cachedSidebarDividerX = nil
                sidebarDividerMissCount = 0
            }
        }

        guard let dividerX = cachedSidebarDividerX else {
            return false
        }

        let regionMinX = dividerX - SidebarResizeInteraction.hitWidthPerSide
        let regionMaxX = dividerX + SidebarResizeInteraction.hitWidthPerSide
        return point.x >= regionMinX && point.x <= regionMaxX
    }

    private func updateDividerCursor(at point: NSPoint) {
        let resolvedDividerHit = splitDividerHit(at: point)
        let resolvedHostedInspectorHit = resolvedDividerHit == nil ? hostedInspectorDividerHit(at: point) : nil
        updateDividerCursor(
            at: point,
            resolvedDividerHit: resolvedDividerHit,
            resolvedHostedInspectorHit: resolvedHostedInspectorHit
        )
    }

    // Trusts the caller's resolved hits verbatim — a caller-computed nil is a
    // real "no hit", not a request to re-scan. (The previous `hit ?? rescan`
    // contract re-ran the per-slot descendant scan on every pointer event in
    // the common no-inspector case, doubling hitTest's divider cost.)
    private func updateDividerCursor(
        at point: NSPoint,
        resolvedDividerHit: DividerHit?,
        resolvedHostedInspectorHit: HostedInspectorDividerHit?
    ) {
        if shouldPassThroughToSidebarResizer(
            at: point,
            dividerHit: resolvedDividerHit,
            hostedInspectorHit: resolvedHostedInspectorHit
        ) {
            clearActiveDividerCursor(restoreArrow: false)
            return
        }

        let nextKind = resolvedDividerHit?.kind ?? (resolvedHostedInspectorHit == nil ? nil : .vertical)
        guard let nextKind else {
            clearActiveDividerCursor(restoreArrow: true)
            return
        }
        activeDividerCursorKind = nextKind
        nextKind.cursor.set()
    }

    private func nativeHostedInspectorHit(
        at point: NSPoint,
        hostedInspectorHit: HostedInspectorDividerHit
    ) -> NSView? {
        guard let nativeHit = super.hitTest(point), nativeHit !== self else { return nil }
        if nativeHit === hostedInspectorHit.pageView ||
            nativeHit.isDescendant(of: hostedInspectorHit.pageView) {
            return nil
        }
        if nativeHit === hostedInspectorHit.inspectorView ||
            nativeHit.isDescendant(of: hostedInspectorHit.inspectorView) {
            return nativeHit
        }
        if hostedInspectorHit.inspectorView.isDescendant(of: nativeHit),
           !(hostedInspectorHit.pageView === nativeHit || hostedInspectorHit.pageView.isDescendant(of: nativeHit)) {
            return nativeHit
        }
        return nil
    }

    private func clearActiveDividerCursor(restoreArrow: Bool) {
        guard activeDividerCursorKind != nil else { return }
        window?.invalidateCursorRects(for: self)
        activeDividerCursorKind = nil
        if restoreArrow {
            NSCursor.arrow.set()
        }
    }

    private func splitDividerHit(at point: NSPoint) -> DividerHit? {
        guard window != nil else { return nil }
        let windowPoint = convert(point, to: nil)
        guard let rootView = dividerSearchRootView() else { return nil }
        return Self.dividerHit(at: windowPoint, in: rootView, hostView: self)
    }

    private func dividerSearchRootView() -> NSView? {
        if let container = superview {
            return container
        }
        return window?.contentView
    }

    private func shouldPassThroughToSplitDivider(at point: NSPoint) -> Bool {
        guard let dividerHit = splitDividerHit(at: point) else { return false }
        // Portal host should pass split-divider events through to app layout splits,
        // but keep WebKit inspector/internal split dividers interactive.
        return !dividerHit.isInHostedContent
    }

    static func shouldPassThroughToDragTargets(
        pasteboardTypes: [NSPasteboard.PasteboardType]?,
        eventType: NSEvent.EventType?
    ) -> Bool {
        if DragOverlayRoutingPolicy.shouldPassThroughPortalHitTesting(
            pasteboardTypes: pasteboardTypes,
            eventType: eventType
        ) {
            return true
        }

        guard let eventType else { return false }
        switch eventType {
        case .cursorUpdate, .mouseEntered, .mouseExited, .mouseMoved:
            // Browser-side tab drags can surface as hover events with a mixed
            // pasteboard payload (tabtransfer plus promised-file UTIs). Prefer
            // the explicit Bonsplit drag types so WKWebView cannot steal the
            // session as a file upload.
            return DragOverlayRoutingPolicy.hasBonsplitTabTransfer(pasteboardTypes)
                || DragOverlayRoutingPolicy.hasSidebarWorkspaceReorder(pasteboardTypes)
        default:
            return false
        }
    }

    private func hostedInspectorDividerHit(at point: NSPoint) -> HostedInspectorDividerHit? {
        let visibleSlots = subviews.compactMap { $0 as? WindowBrowserSlotView }
            .filter { !$0.isHidden && $0.window != nil && $0.frame.height > 1 }

        for slot in visibleSlots {
            let pointInSlot = slot.convert(point, from: self)
            guard slot.bounds.contains(pointInSlot),
                  let hit = cachedHostedInspectorDividerCandidate(in: slot) else {
                continue
            }

            if hostedInspectorDividerHitRect(for: hit).contains(pointInSlot) {
                return hit
            }
        }

        return nil
    }

    private func hostedInspectorDividerCandidate(in slot: WindowBrowserSlotView) -> HostedInspectorDividerHit? {
        // Reached only on cache miss/invalidation (see
        // cachedHostedInspectorDividerCandidate). A stream of these per pointer
        // move in /tmp/c11-portal.log means the cache is not holding.
        portalLog("browser.inspectorScan", "slot=\(portalLogToken(slot))")
        let inspectorCandidates = Self.collectVisibleInspectorCandidates(in: slot)
            .sorted { lhs, rhs in
                let lhsFrame = slot.convert(lhs.bounds, from: lhs)
                let rhsFrame = slot.convert(rhs.bounds, from: rhs)
                return lhsFrame.minX < rhsFrame.minX
            }

        var bestHit: HostedInspectorDividerHit?
        var bestScore = -CGFloat.greatestFiniteMagnitude

        for inspectorCandidate in inspectorCandidates {
            guard let candidate = hostedInspectorDividerCandidate(in: slot, startingAt: inspectorCandidate) else {
                continue
            }
            let score = hostedInspectorDividerCandidateScore(candidate)
            if score > bestScore {
                bestScore = score
                bestHit = candidate
            }
        }

        return bestHit
    }

    private func hostedInspectorDividerCandidate(
        in slot: WindowBrowserSlotView,
        startingAt inspectorLeaf: NSView
    ) -> HostedInspectorDividerHit? {
        var current: NSView? = inspectorLeaf
        var bestHit: HostedInspectorDividerHit?

        while let inspectorView = current, inspectorView !== slot {
            guard let containerView = inspectorView.superview else { break }

            let pageCandidates = containerView.subviews.compactMap { candidate -> (view: NSView, dockSide: HostedInspectorDockSide)? in
                guard Self.isVisibleHostedInspectorSiblingCandidate(candidate) else { return nil }
                guard candidate !== inspectorView else { return nil }
                guard Self.verticalOverlap(between: candidate.frame, and: inspectorView.frame) > 8 else {
                    return nil
                }
                guard let dockSide = HostedInspectorDockSide.resolve(
                    pageFrame: candidate.frame,
                    inspectorFrame: inspectorView.frame
                ) else {
                    return nil
                }
                return (view: candidate, dockSide: dockSide)
            }

            if let pageCandidate = pageCandidates.max(by: {
                hostedInspectorPageCandidateScore($0.view, inspectorView: inspectorView)
                    < hostedInspectorPageCandidateScore($1.view, inspectorView: inspectorView)
            }) {
                bestHit = HostedInspectorDividerHit(
                    slotView: slot,
                    containerView: containerView,
                    pageView: pageCandidate.view,
                    inspectorView: inspectorView,
                    dockSide: pageCandidate.dockSide
                )
            }

            current = containerView
        }

        return bestHit
    }

    private func hostedInspectorDividerHitRect(for hit: HostedInspectorDividerHit) -> NSRect {
        let slotBounds = hit.slotView.bounds
        let pageFrame = hit.slotView.convert(hit.pageView.bounds, from: hit.pageView)
        let inspectorFrame = hit.slotView.convert(hit.inspectorView.bounds, from: hit.inspectorView)
        return hit.dockSide.dividerHitRect(
            in: slotBounds,
            pageFrame: pageFrame,
            inspectorFrame: inspectorFrame,
            expansion: Self.hostedInspectorDividerHitExpansion
        )
    }

    private func hostedInspectorDividerCandidateScore(_ hit: HostedInspectorDividerHit) -> CGFloat {
        let pageFrame = hit.slotView.convert(hit.pageView.bounds, from: hit.pageView)
        let inspectorFrame = hit.slotView.convert(hit.inspectorView.bounds, from: hit.inspectorView)
        let overlap = Self.verticalOverlap(between: pageFrame, and: inspectorFrame)
        let coverageWidth = max(pageFrame.maxX, inspectorFrame.maxX) - min(pageFrame.minX, inspectorFrame.minX)
        return (overlap * 1_000) + coverageWidth + pageFrame.width
    }

    private func hostedInspectorPageCandidateScore(_ pageView: NSView, inspectorView: NSView) -> CGFloat {
        let overlap = Self.verticalOverlap(between: pageView.frame, and: inspectorView.frame)
        let coverageWidth = max(pageView.frame.maxX, inspectorView.frame.maxX) - min(pageView.frame.minX, inspectorView.frame.minX)
        return (overlap * 1_000) + coverageWidth + pageView.frame.width
    }

    private func reapplyHostedInspectorDividersIfNeeded(reason: String) {
        let visibleSlots = subviews.compactMap { $0 as? WindowBrowserSlotView }
            .filter { !$0.isHidden && $0.window != nil && $0.frame.height > 1 }
        for slot in visibleSlots {
            reapplyHostedInspectorDividerIfNeeded(in: slot, reason: reason)
        }
    }

    private func scheduleHostedInspectorDividerReapply(in slot: WindowBrowserSlotView, reason: String) {
        guard slot.preferredHostedInspectorWidth != nil else { return }
        DispatchQueue.main.async { [weak self, weak slot] in
            guard let self, let slot, slot.isDescendant(of: self) else { return }
            self.reapplyHostedInspectorDividerIfNeeded(in: slot, reason: reason)
        }
    }

    @discardableResult
    fileprivate func reapplyHostedInspectorDividerIfNeeded(in slot: WindowBrowserSlotView, reason: String) -> Bool {
        guard !slot.isHostedInspectorDividerDragActive else {
#if DEBUG
            dlog(
                "browser.portal.manualInspectorDrag stage=skipReapply slot=\(browserPortalDebugToken(slot)) " +
                "reason=\(reason)"
            )
#endif
            return false
        }
        guard let preferredWidth = slot.resolvedPreferredHostedInspectorWidth(in: slot.bounds) else { return false }
        // Layout/sync churn can rearrange the slot's subtree without tripping the
        // cheap validity check (same views, different frames/dock side). Rescan
        // here and let the fresh result repopulate the cache for the hit-test path.
        invalidateHostedInspectorCandidateCache(for: slot)
        guard let hit = cachedHostedInspectorDividerCandidate(in: slot) else { return false }
        let oldPageFrame = hit.pageView.frame
        let oldInspectorFrame = hit.inspectorView.frame
        _ = applyHostedInspectorDividerWidth(
            preferredWidth,
            to: hit,
            minimumInspectorWidth: Self.minimumHostedInspectorWidth,
            reason: reason
        )
        return !Self.rectApproximatelyEqual(oldPageFrame, hit.pageView.frame, epsilon: 0.5) ||
            !Self.rectApproximatelyEqual(oldInspectorFrame, hit.inspectorView.frame, epsilon: 0.5)
    }

    @discardableResult
    private func applyHostedInspectorDividerWidth(
        _ preferredWidth: CGFloat,
        to hit: HostedInspectorDividerHit,
        minimumInspectorWidth: CGFloat,
        reason: String
    ) -> (pageFrame: NSRect, inspectorFrame: NSRect) {
        let containerBounds = hit.containerView.bounds
        let nextFrames = hit.dockSide.resizedFrames(
            preferredWidth: preferredWidth,
            in: containerBounds,
            pageFrame: hit.pageView.frame,
            inspectorFrame: hit.inspectorView.frame,
            minimumInspectorWidth: minimumInspectorWidth
        )
        let pageFrame = nextFrames.pageFrame
        let inspectorFrame = nextFrames.inspectorFrame

        let oldPageFrame = hit.pageView.frame
        let oldInspectorFrame = hit.inspectorView.frame
        let pageChanged = !Self.rectApproximatelyEqual(pageFrame, oldPageFrame, epsilon: 0.5)
        let inspectorChanged = !Self.rectApproximatelyEqual(inspectorFrame, oldInspectorFrame, epsilon: 0.5)
        guard pageChanged || inspectorChanged else {
            return (pageFrame, inspectorFrame)
        }

        hit.slotView.isApplyingHostedInspectorLayout = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hit.pageView.frame = pageFrame
        hit.inspectorView.frame = inspectorFrame
        CATransaction.commit()
        hit.slotView.isApplyingHostedInspectorLayout = false

        let isLiveDrag = reason == "drag"
        hit.pageView.needsDisplay = true
        hit.pageView.setNeedsDisplay(hit.pageView.bounds)
        hit.inspectorView.needsDisplay = true
        hit.inspectorView.setNeedsDisplay(hit.inspectorView.bounds)
        hit.containerView.needsDisplay = true
        hit.containerView.setNeedsDisplay(hit.containerView.bounds)
        hit.slotView.needsDisplay = true
        hit.slotView.setNeedsDisplay(hit.slotView.bounds)
#if DEBUG
        dlog(
            "browser.portal.manualInspectorDrag stage=reapply slot=\(browserPortalDebugToken(hit.slotView)) " +
            "container=\(browserPortalDebugToken(hit.containerView)) reason=\(reason) " +
            "preferredWidth=\(String(format: "%.1f", preferredWidth)) " +
            "liveDrag=\(isLiveDrag ? 1 : 0) " +
            "pageChanged=\(pageChanged ? 1 : 0) inspectorChanged=\(inspectorChanged ? 1 : 0) " +
            "oldPageFrame=\(browserPortalDebugFrame(oldPageFrame)) oldInspectorFrame=\(browserPortalDebugFrame(oldInspectorFrame)) " +
            "pageFrame=\(browserPortalDebugFrame(pageFrame)) " +
            "inspectorFrame=\(browserPortalDebugFrame(inspectorFrame))"
        )
#endif
        return (pageFrame, inspectorFrame)
    }
    private static func dividerHit(
        at windowPoint: NSPoint,
        in view: NSView,
        hostView: WindowBrowserHostView
    ) -> DividerHit? {
        guard !view.isHidden else { return nil }

        if let splitView = view as? NSSplitView {
            let pointInSplit = splitView.convert(windowPoint, from: nil)
            if splitView.bounds.contains(pointInSplit) {
                let expansion: CGFloat = 5
                let dividerCount = max(0, splitView.arrangedSubviews.count - 1)
                for dividerIndex in 0..<dividerCount {
                    let first = splitView.arrangedSubviews[dividerIndex].frame
                    let second = splitView.arrangedSubviews[dividerIndex + 1].frame
                    let thickness = splitView.dividerThickness
                    let dividerRect: NSRect
                    if splitView.isVertical {
                        // Keep divider hit-testing active even when one side is nearly collapsed,
                        // so users can drag the divider back out from the border.
                        // But ignore transient states where both panes are effectively 0-width.
                        guard first.width > 1 || second.width > 1 else { continue }
                        let x = max(0, first.maxX)
                        dividerRect = NSRect(
                            x: x,
                            y: 0,
                            width: thickness,
                            height: splitView.bounds.height
                        )
                    } else {
                        // Same behavior for horizontal splits with a near-zero-height pane.
                        guard first.height > 1 || second.height > 1 else { continue }
                        let y = max(0, first.maxY)
                        dividerRect = NSRect(
                            x: 0,
                            y: y,
                            width: splitView.bounds.width,
                            height: thickness
                        )
                    }
                    let expanded = dividerRect.insetBy(dx: -expansion, dy: -expansion)
                    if expanded.contains(pointInSplit) {
                        return DividerHit(
                            kind: splitView.isVertical ? .vertical : .horizontal,
                            isInHostedContent: splitView.isDescendant(of: hostView)
                        )
                    }
                }
            }
        }

        for subview in view.subviews.reversed() {
            if let hit = dividerHit(at: windowPoint, in: subview, hostView: hostView) {
                return hit
            }
        }

        return nil
    }

    private static func verticalOverlap(between lhs: NSRect, and rhs: NSRect) -> CGFloat {
        max(0, min(lhs.maxY, rhs.maxY) - max(lhs.minY, rhs.minY))
    }

    private static func rectApproximatelyEqual(_ lhs: NSRect, _ rhs: NSRect, epsilon: CGFloat = 0.01) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= epsilon &&
            abs(lhs.origin.y - rhs.origin.y) <= epsilon &&
            abs(lhs.size.width - rhs.size.width) <= epsilon &&
            abs(lhs.size.height - rhs.size.height) <= epsilon
    }

    private static func sizeApproximatelyEqual(_ lhs: NSSize, _ rhs: NSSize, epsilon: CGFloat = 0.01) -> Bool {
        abs(lhs.width - rhs.width) <= epsilon &&
            abs(lhs.height - rhs.height) <= epsilon
    }

    /// Collect visible WKInspector* candidate views under `root`, pruning each
    /// matched view's subtree. Nested inspector views resolve to the same
    /// top-level container pair via the upward walk in
    /// `hostedInspectorDividerCandidate(in:startingAt:)` (bestHit is overwritten
    /// up to the highest container with a valid page sibling), so descending
    /// into a match only re-derives the same hit.
    private static func collectVisibleInspectorCandidates(in root: NSView) -> [NSView] {
        var candidates: [NSView] = []
        var stack = Array(root.subviews.reversed())
        while let view = stack.popLast() {
            if isVisibleHostedInspectorCandidate(view), isInspectorView(view) {
                candidates.append(view)
                continue
            }
            stack.append(contentsOf: view.subviews.reversed())
        }
        return candidates
    }

    private static func isInspectorView(_ view: NSView) -> Bool {
        String(describing: type(of: view)).contains("WKInspector")
    }

    private static func isVisibleHostedInspectorCandidate(_ view: NSView) -> Bool {
        !view.isHidden &&
            view.alphaValue > 0 &&
            view.frame.width > 1 &&
            view.frame.height > 1
    }

    private static func isVisibleHostedInspectorSiblingCandidate(_ view: NSView) -> Bool {
        !view.isHidden &&
            view.alphaValue > 0 &&
            view.frame.height > 1
    }

    private static func collectSplitDividerRegions(in view: NSView, into result: inout [DividerRegion]) {
        guard !view.isHidden else { return }

        if let splitView = view as? NSSplitView {
            let dividerCount = max(0, splitView.arrangedSubviews.count - 1)
            for dividerIndex in 0..<dividerCount {
                let first = splitView.arrangedSubviews[dividerIndex].frame
                let second = splitView.arrangedSubviews[dividerIndex + 1].frame
                let thickness = splitView.dividerThickness
                let dividerRect: NSRect
                if splitView.isVertical {
                    guard first.width > 1 || second.width > 1 else { continue }
                    let x = max(0, first.maxX)
                    dividerRect = NSRect(x: x, y: 0, width: thickness, height: splitView.bounds.height)
                } else {
                    guard first.height > 1 || second.height > 1 else { continue }
                    let y = max(0, first.maxY)
                    dividerRect = NSRect(x: 0, y: y, width: splitView.bounds.width, height: thickness)
                }
                let dividerRectInWindow = splitView.convert(dividerRect, to: nil)
                guard dividerRectInWindow.width > 0, dividerRectInWindow.height > 0 else { continue }
                result.append(
                    DividerRegion(
                        rectInWindow: dividerRectInWindow,
                        isVertical: splitView.isVertical
                    )
                )
            }
        }

        for subview in view.subviews {
            collectSplitDividerRegions(in: subview, into: &result)
        }
    }

}

private final class BrowserDropZoneOverlayView: NSView {
    override var acceptsFirstResponder: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

struct BrowserPortalSearchOverlayConfiguration {
    let panelId: UUID
    let searchState: BrowserSearchState
    let focusRequestGeneration: UInt64
    let canApplyFocusRequest: (UInt64) -> Bool
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onClose: () -> Void
    let onFieldDidFocus: () -> Void
}

/// Pane-interaction overlay hook for WebView-backed browser panels. The overlay
/// host observes `runtime.$active[panelId]` itself, so this configuration just
/// identifies the (panel, runtime) pair the slot view should attach to.
struct BrowserPortalAreaInteractionConfiguration {
    let panelId: UUID
    let runtime: AreaInteractionRuntime
}

private final class BrowserCompanionAccessibilitySnapshot {
    weak var view: NSView?
    let wasHidden: Bool

    init(view: NSView, wasHidden: Bool) {
        self.view = view
        self.wasHidden = wasHidden
    }
}

private final class BrowserCompanionRevealButton: NSButton {
    weak var companionHost: BrowserCompanionOverlayHost?

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        companionHost?.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        companionHost?.keyUp(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        companionHost?.beginPointerSequence()
        defer { companionHost?.endPointerSequence() }
        super.mouseDown(with: event)
    }
}

/// AppKit-owned inertness boundary for companion-linked browser content.
///
/// The host remains a real hit target while blocked, owns keyboard focus, and
/// accessibility-hides the page plus any attached WebKit inspector roots. A
/// reveal requested by mouse-down keeps the host installed through the matching
/// mouse-up so that release cannot fall through to the newly revealed page.
final class BrowserCompanionOverlayHost: NSVisualEffectView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let revealButton = BrowserCompanionRevealButton(
        title: String(
            localized: "agentCompanion.portal.viewAnyway",
            defaultValue: "View anyway"
        ),
        target: nil,
        action: nil
    )

    private var configuration: BrowserPortalCompanionConfiguration?
    private var accessibilitySnapshots: [ObjectIdentifier: BrowserCompanionAccessibilitySnapshot] = [:]
    private weak var priorFirstResponder: NSResponder?
    private var isPointerSequenceActive = false
    private var activationKeyCode: UInt16?
    private var hasPendingConfiguration = false
    private var pendingConfiguration: BrowserPortalCompanionConfiguration?
    private var shouldAcquireKeyboardFocus = false

    override var acceptsFirstResponder: Bool { isBlocking }

    var isBlocking: Bool {
        configuration?.state.blocksWebContent == true && !isHidden
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.72).cgColor
        autoresizingMask = [.width, .height]
        isHidden = true

        titleLabel.alignment = .center
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byWordWrapping
        detailLabel.alignment = .center
        detailLabel.font = .systemFont(ofSize: 13)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.maximumNumberOfLines = 3
        detailLabel.lineBreakMode = .byWordWrapping
        revealButton.bezelStyle = .rounded
        revealButton.controlSize = .large
        revealButton.target = self
        revealButton.action = #selector(revealButtonPressed(_:))
        revealButton.companionHost = self

        let stack = NSStackView(views: [titleLabel, detailLabel, revealButton])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
            detailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
        ])

        setAccessibilityRole(.group)
        setAccessibilityLabel(
            String(
                localized: "agentCompanion.portal.accessibilityLabel",
                defaultValue: "Agent companion browser privacy veil"
            )
        )
        revealButton.setAccessibilityLabel(
            String(
                localized: "agentCompanion.portal.viewAnyway",
                defaultValue: "View anyway"
            )
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isBlocking else { return nil }
        return super.hitTest(point) ?? self
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil || (window != nil && newWindow !== window) {
            configuration = nil
            deactivate(restoreResponder: false)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, configuration?.state.blocksWebContent == true else { return }
        isHidden = false
    }

    override func mouseDown(with event: NSEvent) {
        guard isBlocking else { return }
        beginPointerSequence()
        requestReveal()
    }

    override func mouseUp(with event: NSEvent) {
        guard isPointerSequenceActive || isBlocking else { return }
        endPointerSequence()
    }

    override func rightMouseDown(with event: NSEvent) {
        // The veil is an inertness boundary. Context clicks never reach WebKit.
    }

    override func otherMouseDown(with event: NSEvent) {
        // Auxiliary-button navigation must not reach the covered page.
    }

    override func scrollWheel(with event: NSEvent) {
        // Scrolling is consumed while the page is veiled.
    }

    override func keyDown(with event: NSEvent) {
        guard isBlocking else { return }
        switch event.keyCode {
        case 36, 49, 76: // Return, Space, keypad Enter
            guard activationKeyCode == nil else { return }
            activationKeyCode = event.keyCode
            requestReveal()
        case 48: // Tab: keep traversal inside the AppKit overlay layer.
            if event.modifierFlags.contains(.shift) {
                window?.selectPreviousKeyView(nil)
            } else {
                window?.selectNextKeyView(nil)
            }
        default:
            // Deliberately consume all other keys; forwarding to super can route
            // them back into a WKContentView through the responder chain.
            break
        }
    }

    override func keyUp(with event: NSEvent) {
        guard isBlocking || activationKeyCode != nil else { return }
        guard activationKeyCode == event.keyCode else { return }
        activationKeyCode = nil
        finishDeferredRevealInputIfNeeded()
    }

    func apply(
        configuration: BrowserPortalCompanionConfiguration?,
        coveredViews: [NSView],
        restoreResponder: Bool
    ) {
        if isPointerSequenceActive || activationKeyCode != nil {
            if configuration?.state.blocksWebContent == true {
                // A newer blocking state supersedes a reveal queued by the
                // current input sequence. Never let stale nonblocking state
                // expose WebKit when the matching mouse/key release arrives.
                pendingConfiguration = nil
                hasPendingConfiguration = false
            } else {
                pendingConfiguration = configuration
                hasPendingConfiguration = true
                return
            }
        }

        self.configuration = configuration
        guard configuration?.state.blocksWebContent == true else {
            deactivate(restoreResponder: restoreResponder)
            return
        }

        configureContent(for: configuration!.state.presentation)
        isHidden = false
        cacheAndHideAccessibility(for: coveredViews)
        if let window {
            capturePriorFirstResponderIfNeeded(in: window, coveredViews: coveredViews)
        }
    }

    func updateCoveredViews(_ coveredViews: [NSView]) {
        guard isBlocking else { return }
        cacheAndHideAccessibility(for: coveredViews)
    }

    func restoreAccessibility(for view: NSView) {
        let viewId = ObjectIdentifier(view)
        guard let snapshot = accessibilitySnapshots.removeValue(forKey: viewId) else { return }
        snapshot.view?.setAccessibilityHidden(snapshot.wasHidden)
    }

    @discardableResult
    func requestKeyboardFocus(reason: String, force: Bool = false) -> Bool {
        guard isBlocking, let window else { return false }
        if window.firstResponder === revealButton || window.firstResponder === self {
            return true
        }
        if force {
            shouldAcquireKeyboardFocus = true
        }
        guard shouldAcquireKeyboardFocus else { return false }
        if let currentResponder = window.firstResponder,
           !responderBelongsToCoveredView(currentResponder) {
            // The operator moved to another pane. Layer refreshes must never
            // pull focus back merely because this browser remains veiled.
            shouldAcquireKeyboardFocus = false
            return false
        }
        if window.makeFirstResponder(revealButton) { return true }
        window.makeFirstResponder(nil)
        return window.makeFirstResponder(revealButton) || window.makeFirstResponder(self)
    }

    fileprivate func beginPointerSequence() {
        guard isBlocking else { return }
        isPointerSequenceActive = true
    }

    fileprivate func endPointerSequence() {
        isPointerSequenceActive = false
        finishDeferredRevealInputIfNeeded()
    }

    private func finishDeferredRevealInputIfNeeded() {
        guard !isPointerSequenceActive, activationKeyCode == nil else { return }
        guard hasPendingConfiguration else { return }
        let pending = pendingConfiguration
        pendingConfiguration = nil
        hasPendingConfiguration = false
        apply(configuration: pending, coveredViews: [], restoreResponder: true)
    }

    @objc private func revealButtonPressed(_ sender: Any?) {
        requestReveal()
    }

    private func requestReveal() {
        guard let configuration, configuration.state.blocksWebContent else { return }
        configuration.onReveal()
    }

    private func configureContent(for presentation: BrowserCompanionPresentation) {
        switch presentation {
        case .veiled(let linked, let active):
            titleLabel.stringValue = String(
                localized: "agentCompanion.portal.linkedTitle",
                defaultValue: "This page belongs to \(linked.identity.displayName)"
            )
            detailLabel.stringValue = String(
                localized: "agentCompanion.portal.activeDetail",
                defaultValue: "\(active.identity.displayName) is active. Reveal this page only if you intend to cross agent contexts."
            )
        case .orphaned(let link):
            let name = link.lastKnownName?.trimmingCharacters(in: .whitespacesAndNewlines)
            titleLabel.stringValue = String(
                localized: "agentCompanion.portal.orphanedTitle",
                defaultValue: "This page belongs to an unavailable agent"
            )
            detailLabel.stringValue = name.flatMap { $0.isEmpty ? nil : $0 }.map {
                String(
                    localized: "agentCompanion.portal.orphanedDetail",
                    defaultValue: "The linked agent \($0) is no longer available."
                )
            } ?? String(
                localized: "agentCompanion.portal.orphanedDetailUnknown",
                defaultValue: "The linked agent is no longer available."
            )
        default:
            titleLabel.stringValue = String(
                localized: "agentCompanion.portal.genericTitle",
                defaultValue: "This companion page is private"
            )
            detailLabel.stringValue = ""
        }
    }

    private func cacheAndHideAccessibility(for views: [NSView]) {
        for view in views {
            let viewId = ObjectIdentifier(view)
            if accessibilitySnapshots[viewId] == nil {
                accessibilitySnapshots[viewId] = BrowserCompanionAccessibilitySnapshot(
                    view: view,
                    wasHidden: view.isAccessibilityHidden()
                )
            }
            view.setAccessibilityHidden(true)
        }
    }

    private func capturePriorFirstResponderIfNeeded(in window: NSWindow, coveredViews: [NSView]) {
        guard priorFirstResponder == nil,
              let responder = window.firstResponder,
              responder !== self,
              responder !== revealButton,
              let owningView = responder.browserPortalOwningView,
              coveredViews.contains(where: { owningView === $0 || owningView.isDescendant(of: $0) })
        else { return }
        priorFirstResponder = responder
        shouldAcquireKeyboardFocus = true
    }

    private func responderBelongsToCoveredView(_ responder: NSResponder) -> Bool {
        guard let owningView = responder.browserPortalOwningView else { return false }
        return accessibilitySnapshots.values.contains { snapshot in
            guard let coveredView = snapshot.view else { return false }
            return owningView === coveredView || owningView.isDescendant(of: coveredView)
        }
    }

    private func deactivate(restoreResponder: Bool) {
        let currentWindow = window
        let overlayOwnedFirstResponderBeforeHide =
            currentWindow?.firstResponder === self || currentWindow?.firstResponder === revealButton
        for snapshot in accessibilitySnapshots.values {
            snapshot.view?.setAccessibilityHidden(snapshot.wasHidden)
        }
        accessibilitySnapshots.removeAll()
        isPointerSequenceActive = false
        activationKeyCode = nil
        pendingConfiguration = nil
        hasPendingConfiguration = false
        shouldAcquireKeyboardFocus = false
        isHidden = true

        guard let window = currentWindow else {
            priorFirstResponder = nil
            return
        }
        if restoreResponder,
           overlayOwnedFirstResponderBeforeHide || window.firstResponder == nil,
           let priorFirstResponder,
           priorFirstResponder.acceptsFirstResponder,
           priorFirstResponder.browserPortalOwningView?.window === window {
            _ = window.makeFirstResponder(priorFirstResponder)
        } else if overlayOwnedFirstResponderBeforeHide,
                  window.firstResponder === self || window.firstResponder === revealButton {
            _ = window.makeFirstResponder(nil)
        }
        priorFirstResponder = nil
    }
}

struct BrowserAreaDropContext: Equatable {
    let workspaceId: UUID
    let panelId: UUID
    let paneId: PaneID
}

struct BrowserAreaDragTransfer: Equatable {
    let bonsplitTabId: UUID
    let sourcePaneId: UUID
    let sourceProcessId: Int32

    var isFromCurrentProcess: Bool {
        sourceProcessId == Int32(ProcessInfo.processInfo.processIdentifier)
    }

    static func decode(from pasteboard: NSPasteboard) -> BrowserAreaDragTransfer? {
        if let data = pasteboard.data(forType: DragOverlayRoutingPolicy.bonsplitTabTransferType) {
            return decode(from: data)
        }
        if let raw = pasteboard.string(forType: DragOverlayRoutingPolicy.bonsplitTabTransferType) {
            return decode(from: Data(raw.utf8))
        }
        return nil
    }

    static func decode(from data: Data) -> BrowserAreaDragTransfer? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let bonsplitTab = json["tab"] as? [String: Any],
              let bonsplitTabIdRaw = bonsplitTab["id"] as? String,
              let bonsplitTabId = UUID(uuidString: bonsplitTabIdRaw),
              let sourcePaneIdRaw = json["sourcePaneId"] as? String,
              let sourcePaneId = UUID(uuidString: sourcePaneIdRaw) else {
            return nil
        }

        let sourceProcessId = (json["sourceProcessId"] as? NSNumber)?.int32Value ?? -1
        return BrowserAreaDragTransfer(
            bonsplitTabId: bonsplitTabId,
            sourcePaneId: sourcePaneId,
            sourceProcessId: sourceProcessId
        )
    }
}

struct BrowserAreaSplitTarget: Equatable {
    let orientation: SplitOrientation
    let insertFirst: Bool
}

enum BrowserAreaDropAction: Equatable {
    case noOp
    case move(
        bonsplitTabId: UUID,
        targetWorkspaceId: UUID,
        targetPane: PaneID,
        splitTarget: BrowserAreaSplitTarget?
    )
}

enum BrowserAreaDropRouting {
    private static let padding: CGFloat = 4

    private static func fullAreaSize(for slotSize: CGSize, topChromeHeight: CGFloat) -> CGSize {
        CGSize(width: slotSize.width, height: slotSize.height + max(0, topChromeHeight))
    }

    static func zone(for location: CGPoint, in size: CGSize, topChromeHeight: CGFloat = 0) -> DropZone {
        let fullAreaSize = fullAreaSize(for: size, topChromeHeight: topChromeHeight)
        let edgeRatio: CGFloat = 0.25
        let horizontalEdge = max(80, fullAreaSize.width * edgeRatio)
        let verticalEdge = max(80, fullAreaSize.height * edgeRatio)

        if location.x < horizontalEdge {
            return .left
        } else if location.x > fullAreaSize.width - horizontalEdge {
            return .right
        } else if location.y > fullAreaSize.height - verticalEdge {
            return .top
        } else if location.y < verticalEdge {
            return .bottom
        } else {
            return .center
        }
    }

    static func overlayFrame(for zone: DropZone, in size: CGSize, topChromeHeight: CGFloat = 0) -> CGRect {
        let fullAreaSize = fullAreaSize(for: size, topChromeHeight: topChromeHeight)
        switch zone {
        case .center:
            return CGRect(
                x: padding,
                y: padding,
                width: fullAreaSize.width - padding * 2,
                height: fullAreaSize.height - padding * 2
            )
        case .left:
            return CGRect(
                x: padding,
                y: padding,
                width: fullAreaSize.width / 2 - padding,
                height: fullAreaSize.height - padding * 2
            )
        case .right:
            return CGRect(
                x: fullAreaSize.width / 2,
                y: padding,
                width: fullAreaSize.width / 2 - padding,
                height: fullAreaSize.height - padding * 2
            )
        case .top:
            return CGRect(
                x: padding,
                y: fullAreaSize.height / 2,
                width: fullAreaSize.width - padding * 2,
                height: fullAreaSize.height / 2 - padding
            )
        case .bottom:
            return CGRect(
                x: padding,
                y: padding,
                width: fullAreaSize.width - padding * 2,
                height: fullAreaSize.height / 2 - padding
            )
        }
    }

    static func action(
        for transfer: BrowserAreaDragTransfer,
        target: BrowserAreaDropContext,
        zone: DropZone
    ) -> BrowserAreaDropAction? {
        if zone == .center, transfer.sourcePaneId == target.paneId.id {
            return .noOp
        }

        let splitTarget: BrowserAreaSplitTarget?
        switch zone {
        case .center:
            splitTarget = nil
        case .left:
            splitTarget = BrowserAreaSplitTarget(orientation: .horizontal, insertFirst: true)
        case .right:
            splitTarget = BrowserAreaSplitTarget(orientation: .horizontal, insertFirst: false)
        case .top:
            splitTarget = BrowserAreaSplitTarget(orientation: .vertical, insertFirst: true)
        case .bottom:
            splitTarget = BrowserAreaSplitTarget(orientation: .vertical, insertFirst: false)
        }

        return .move(
            bonsplitTabId: transfer.bonsplitTabId,
            targetWorkspaceId: target.workspaceId,
            targetPane: target.paneId,
            splitTarget: splitTarget
        )
    }
}

final class BrowserAreaDropTargetView: NSView {
    weak var slotView: WindowBrowserSlotView?
    var dropContext: BrowserAreaDropContext?
    private var activeZone: DropZone?
#if DEBUG
    private var lastHitTestSignature: String?
#endif

    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([DragOverlayRoutingPolicy.bonsplitTabTransferType])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    static func shouldCaptureHitTesting(
        pasteboardTypes: [NSPasteboard.PasteboardType]?,
        eventType: NSEvent.EventType?
    ) -> Bool {
        guard DragOverlayRoutingPolicy.hasBonsplitTabTransfer(pasteboardTypes) else { return false }
        guard let eventType else { return false }

        switch eventType {
        case .cursorUpdate,
             .mouseEntered,
             .mouseExited,
             .mouseMoved,
             .leftMouseDragged,
             .rightMouseDragged,
             .otherMouseDragged,
             .appKitDefined,
             .applicationDefined,
             .systemDefined,
             .periodic:
            return true
        default:
            return false
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(point), dropContext != nil else { return nil }

        let pasteboardTypes = NSPasteboard(name: .drag).types
        let eventType = NSApp.currentEvent?.type
        let capture = Self.shouldCaptureHitTesting(
            pasteboardTypes: pasteboardTypes,
            eventType: eventType
        )
#if DEBUG
        logHitTestDecision(capture: capture, pasteboardTypes: pasteboardTypes, eventType: eventType)
#endif
        return capture ? self : nil
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        updateDragState(sender, phase: "entered")
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        updateDragState(sender, phase: "updated")
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        clearDragState(phase: "exited")
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer {
            clearDragState(phase: "perform.clear")
        }

        guard let dropContext,
              let transfer = BrowserAreaDragTransfer.decode(from: sender.draggingPasteboard),
              transfer.isFromCurrentProcess else {
#if DEBUG
            dlog("browser.paneDrop.perform allowed=0 reason=missingTransfer")
#endif
            return false
        }

        let location = convert(sender.draggingLocation, from: nil)
        let zone = BrowserAreaDropRouting.zone(
            for: location,
            in: bounds.size,
            topChromeHeight: slotView?.effectivePaneTopChromeHeight() ?? 0
        )
        guard let action = BrowserAreaDropRouting.action(
            for: transfer,
            target: dropContext,
            zone: zone
        ) else {
#if DEBUG
            dlog(
                "browser.paneDrop.perform allowed=0 panel=\(dropContext.panelId.uuidString.prefix(5)) " +
                "reason=noAction zone=\(zone)"
            )
#endif
            return false
        }

        switch action {
        case .noOp:
#if DEBUG
            dlog(
                "browser.paneDrop.perform allowed=1 panel=\(dropContext.panelId.uuidString.prefix(5)) " +
                "tab=\(transfer.bonsplitTabId.uuidString.prefix(5)) action=noop"
            )
#endif
            return true
        case .move(let bonsplitTabId, let workspaceId, let targetPane, let splitTarget):
            let moved = AppDelegate.shared?.moveBonsplitTab(
                bonsplitTabId: bonsplitTabId,
                toWorkspace: workspaceId,
                targetPane: targetPane,
                splitTarget: splitTarget.map { ($0.orientation, $0.insertFirst) },
                focus: true,
                focusWindow: true
            ) ?? false
#if DEBUG
            let splitLabel = splitTarget.map {
                "\($0.orientation.rawValue):\($0.insertFirst ? 1 : 0)"
            } ?? "none"
            dlog(
                "browser.paneDrop.perform panel=\(dropContext.panelId.uuidString.prefix(5)) " +
                "tab=\(bonsplitTabId.uuidString.prefix(5)) zone=\(zone) pane=\(targetPane.id.uuidString.prefix(5)) " +
                "split=\(splitLabel) moved=\(moved ? 1 : 0)"
            )
#endif
            return moved
        }
    }

    private func updateDragState(_ sender: any NSDraggingInfo, phase: String) -> NSDragOperation {
        guard let dropContext,
              let transfer = BrowserAreaDragTransfer.decode(from: sender.draggingPasteboard),
              transfer.isFromCurrentProcess else {
            clearDragState(phase: "\(phase).reject")
            return []
        }

        let location = convert(sender.draggingLocation, from: nil)
        let zone = BrowserAreaDropRouting.zone(
            for: location,
            in: bounds.size,
            topChromeHeight: slotView?.effectivePaneTopChromeHeight() ?? 0
        )
        activeZone = zone
        slotView?.setPortalDragDropZone(zone)
#if DEBUG
        dlog(
            "browser.paneDrop.\(phase) panel=\(dropContext.panelId.uuidString.prefix(5)) " +
            "tab=\(transfer.bonsplitTabId.uuidString.prefix(5)) zone=\(zone)"
        )
#endif
        return .move
    }

    private func clearDragState(phase: String) {
        guard activeZone != nil else { return }
        activeZone = nil
        slotView?.setPortalDragDropZone(nil)
#if DEBUG
        if let dropContext {
            dlog(
                "browser.paneDrop.\(phase) panel=\(dropContext.panelId.uuidString.prefix(5)) zone=none"
            )
        }
#endif
    }

#if DEBUG
    private func logHitTestDecision(
        capture: Bool,
        pasteboardTypes: [NSPasteboard.PasteboardType]?,
        eventType: NSEvent.EventType?
    ) {
        let hasTransferType = DragOverlayRoutingPolicy.hasBonsplitTabTransfer(pasteboardTypes)
        guard hasTransferType || capture else { return }

        let signature = [
            capture ? "1" : "0",
            hasTransferType ? "1" : "0",
            String(describing: dropContext != nil),
            eventType.map { String($0.rawValue) } ?? "nil",
        ].joined(separator: "|")
        guard lastHitTestSignature != signature else { return }
        lastHitTestSignature = signature

        let types = pasteboardTypes?.map(\.rawValue).joined(separator: ",") ?? "-"
        dlog(
            "browser.paneDrop.hitTest capture=\(capture ? 1 : 0) " +
            "hasTransfer=\(hasTransferType ? 1 : 0) context=\(dropContext != nil ? 1 : 0) " +
            "event=\(eventType.map { String($0.rawValue) } ?? "nil") types=\(types)"
        )
    }
#endif
}

final class WindowBrowserSlotView: NSView {
    /// C11H-330: the evaporation bar on this slot's top edge, created on first use.
    let evaporationBarMount = FlagEvaporationBarMount()
    override var isOpaque: Bool { false }
    override var isHidden: Bool {
        didSet {
            guard isHidden, !oldValue, let window else { return }
            yieldOwnedFirstResponderIfNeeded(in: window, reason: "slotHidden")
        }
    }
    private let paneDropTargetView = BrowserAreaDropTargetView(frame: .zero)
    private let dropZoneOverlayView = BrowserDropZoneOverlayView(frame: .zero)
    private var searchOverlayHostingView: NSHostingView<BrowserSearchOverlay>?
    private var searchOverlayConfiguration: BrowserPortalSearchOverlayConfiguration?
    private var companionOverlayHost: BrowserCompanionOverlayHost?
    private var companionConfiguration: BrowserPortalCompanionConfiguration?
    /// A companion veil covers the page: no pointer input, side buttons included, reaches it.
    var companionVeilBlocksPage: Bool { companionOverlayHost?.isBlocking == true }
    private var paneInteractionOverlay: AreaInteractionOverlayHost?
    private var paneInteractionActivityCancellable: AnyCancellable?
    private weak var hostedWebView: WKWebView?
    private var hostedWebViewConstraints: [NSLayoutConstraint] = []
    private var forwardedDropZone: DropZone?
    private var portalDragDropZone: DropZone?
    private var displayedDropZone: DropZone?
    private var dropZoneOverlayAnimationGeneration: UInt64 = 0
    private var isRefreshingInteractionLayers = false
    private var paneTopChromeHeight: CGFloat = 0
    var preferredHostedInspectorWidth: CGFloat?
    private var preferredHostedInspectorWidthFraction: CGFloat?
    fileprivate var isHostedInspectorDividerDragActive = false
    var onHostedInspectorLayout: ((WindowBrowserSlotView) -> Void)?
    // Fired on direct subview add/remove. The host uses this to invalidate its
    // per-slot inspector-divider candidate cache (docked DevTools attach/detach
    // is a direct subview change here).
    var onHierarchyChanged: ((WindowBrowserSlotView) -> Void)?
    fileprivate var isApplyingHostedInspectorLayout = false
    private var lastHostedInspectorLayoutBoundsSize: NSSize?

    override func willRemoveSubview(_ subview: NSView) {
        companionOverlayHost?.restoreAccessibility(for: subview)
        super.willRemoveSubview(subview)
        onHierarchyChanged?(self)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = true
        autoresizingMask = []

        paneDropTargetView.slotView = self

        dropZoneOverlayView.wantsLayer = true
        dropZoneOverlayView.layer?.backgroundColor = cmuxAccentNSColor().withAlphaComponent(0.25).cgColor
        dropZoneOverlayView.layer?.borderColor = cmuxAccentNSColor().cgColor
        dropZoneOverlayView.layer?.borderWidth = 2
        dropZoneOverlayView.layer?.cornerRadius = 8
        dropZoneOverlayView.isHidden = true
        addSubview(paneDropTargetView, positioned: .above, relativeTo: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, let currentWindow = window {
            yieldOwnedFirstResponderIfNeeded(in: currentWindow, reason: "slotWillLeaveWindow")
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func layout() {
        super.layout()
        paneDropTargetView.frame = bounds
        applyResolvedDropZoneOverlay()
        guard !isApplyingHostedInspectorLayout else { return }
        if let previousSize = lastHostedInspectorLayoutBoundsSize,
           Self.sizeApproximatelyEqual(previousSize, bounds.size) {
            return
        }
        lastHostedInspectorLayoutBoundsSize = bounds.size
        onHostedInspectorLayout?(self)
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        attachDropZoneOverlayIfNeeded()
        applyResolvedDropZoneOverlay()
        companionOverlayHost?.updateCoveredViews(companionCoveredViews())
        refreshInteractionLayersAndFocus(reason: "slotMovedToSuperview")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, let companionConfiguration else { return }
        companionOverlayHost?.apply(
            configuration: companionConfiguration,
            coveredViews: companionCoveredViews(),
            restoreResponder: paneInteractionOverlay?.isHidden != false
        )
        refreshInteractionLayersAndFocus(reason: "slotMovedToWindow")
    }

    func recordPreferredHostedInspectorWidth(_ width: CGFloat, containerBounds: NSRect) {
        preferredHostedInspectorWidth = width
        guard containerBounds.width > 0 else {
            preferredHostedInspectorWidthFraction = nil
            return
        }
        preferredHostedInspectorWidthFraction = width / containerBounds.width
    }

    func resolvedPreferredHostedInspectorWidth(in containerBounds: NSRect) -> CGFloat? {
        if let preferredHostedInspectorWidthFraction, containerBounds.width > 0 {
            return max(0, containerBounds.width * preferredHostedInspectorWidthFraction)
        }
        return preferredHostedInspectorWidth
    }

    private static func sizeApproximatelyEqual(_ lhs: NSSize, _ rhs: NSSize, epsilon: CGFloat = 0.5) -> Bool {
        abs(lhs.width - rhs.width) <= epsilon &&
            abs(lhs.height - rhs.height) <= epsilon
    }

    func setDropZoneOverlay(zone: DropZone?) {
        forwardedDropZone = zone
        applyResolvedDropZoneOverlay()
    }

    func setPortalDragDropZone(_ zone: DropZone?) {
        portalDragDropZone = zone
        applyResolvedDropZoneOverlay()
    }

    func setPaneDropContext(_ context: BrowserAreaDropContext?) {
        paneDropTargetView.dropContext = context
    }

    func setPaneTopChromeHeight(_ height: CGFloat) {
        let resolvedHeight = max(0, height)
        guard abs(paneTopChromeHeight - resolvedHeight) > 0.5 else { return }
        paneTopChromeHeight = resolvedHeight
        applyResolvedDropZoneOverlay()
    }

    private func logSearchOverlayEvent(_ action: String, panelId: UUID?) {
#if DEBUG
        let firstResponderSummary: String = {
            guard let firstResponder = window?.firstResponder else { return "nil" }
            if let editor = firstResponder as? NSTextView, editor.isFieldEditor {
                let delegateSummary = editor.delegate.map { String(describing: type(of: $0)) } ?? "nil"
                return "fieldEditor(delegate=\(delegateSummary))"
            }
            return String(describing: type(of: firstResponder))
        }()
        dlog(
            "browser.findbar.portal action=\(action) " +
            "panel=\(panelId?.uuidString.prefix(5) ?? "nil") " +
            "window=\(window?.windowNumber ?? -1) " +
            "firstResponder=\(firstResponderSummary) " +
            "hasOverlay=\(searchOverlayHostingView != nil ? 1 : 0)"
        )
#endif
    }

    func setSearchOverlay(_ configuration: BrowserPortalSearchOverlayConfiguration?) {
        if let configuration, companionConfiguration?.state.blocksWebContent == true {
            _ = closeSearchOverlayBeforeVeil(configuration)
            return
        }

        searchOverlayConfiguration = configuration
        guard let configuration else {
            logSearchOverlayEvent("remove", panelId: nil)
            if let overlay = searchOverlayHostingView {
                objc_setAssociatedObject(
                    overlay,
                    &cmuxBrowserSearchOverlayPanelIdAssociationKey,
                    nil,
                    .OBJC_ASSOCIATION_RETAIN_NONATOMIC
                )
            }
            searchOverlayHostingView?.removeFromSuperview()
            searchOverlayHostingView = nil
            refreshInteractionLayersAndFocus(reason: "searchRemoved")
            return
        }

        logSearchOverlayEvent("set", panelId: configuration.panelId)
        let rootView = BrowserSearchOverlay(
            panelId: configuration.panelId,
            searchState: configuration.searchState,
            focusRequestGeneration: configuration.focusRequestGeneration,
            canApplyFocusRequest: configuration.canApplyFocusRequest,
            onNext: configuration.onNext,
            onPrevious: configuration.onPrevious,
            onClose: configuration.onClose,
            onFieldDidFocus: configuration.onFieldDidFocus
        )

        if let overlay = searchOverlayHostingView {
            logSearchOverlayEvent("updateExisting", panelId: configuration.panelId)
            overlay.rootView = rootView
            objc_setAssociatedObject(
                overlay,
                &cmuxBrowserSearchOverlayPanelIdAssociationKey,
                configuration.panelId,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
            if overlay.superview !== self {
                overlay.removeFromSuperview()
                addSubview(overlay)
                NSLayoutConstraint.activate([
                    overlay.topAnchor.constraint(equalTo: topAnchor),
                    overlay.bottomAnchor.constraint(equalTo: bottomAnchor),
                    overlay.leadingAnchor.constraint(equalTo: leadingAnchor),
                    overlay.trailingAnchor.constraint(equalTo: trailingAnchor),
                ])
            }
            refreshInteractionLayersAndFocus(reason: "searchUpdated")
            return
        }

        let overlay = NSHostingView(rootView: rootView)
        overlay.translatesAutoresizingMaskIntoConstraints = false
        objc_setAssociatedObject(
            overlay,
            &cmuxBrowserSearchOverlayPanelIdAssociationKey,
            configuration.panelId,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
        addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: topAnchor),
            overlay.bottomAnchor.constraint(equalTo: bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        searchOverlayHostingView = overlay
        logSearchOverlayEvent("create", panelId: configuration.panelId)
        refreshInteractionLayersAndFocus(reason: "searchCreated")
    }

    /// Apply the companion privacy state to either a window-portal slot or the
    /// same slot class used by local-inline browser hosting.
    func setCompanion(_ configuration: BrowserPortalCompanionConfiguration?) {
        let beginsBlocking = configuration?.state.blocksWebContent == true
        var yieldedSearchFocus = false
        if beginsBlocking, let searchOverlayConfiguration {
            yieldedSearchFocus = closeSearchOverlayBeforeVeil(searchOverlayConfiguration)
        }

        companionConfiguration = configuration
        guard beginsBlocking || companionOverlayHost != nil else { return }
        let overlay: BrowserCompanionOverlayHost
        if let existing = companionOverlayHost {
            overlay = existing
        } else {
            let created = BrowserCompanionOverlayHost(frame: bounds)
            created.autoresizingMask = [.width, .height]
            addSubview(created, positioned: .above, relativeTo: nil)
            companionOverlayHost = created
            overlay = created
        }

        overlay.frame = bounds
        overlay.apply(
            configuration: configuration,
            coveredViews: companionCoveredViews(),
            restoreResponder: paneInteractionOverlay?.isHidden != false
        )
        if yieldedSearchFocus {
            _ = overlay.requestKeyboardFocus(reason: "searchYieldedForCompanion", force: true)
        }
        refreshInteractionLayersAndFocus(reason: "companionUpdated")
    }

    @discardableResult
    private func closeSearchOverlayBeforeVeil(
        _ configuration: BrowserPortalSearchOverlayConfiguration
    ) -> Bool {
        let yieldedFocus: Bool
        if let window {
            yieldedFocus = yieldSearchOverlayFocusIfOwned(by: configuration.panelId, in: window)
        } else {
            yieldedFocus = false
        }
        searchOverlayConfiguration = nil
        if let overlay = searchOverlayHostingView {
            objc_setAssociatedObject(
                overlay,
                &cmuxBrowserSearchOverlayPanelIdAssociationKey,
                nil,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
            overlay.removeFromSuperview()
        }
        searchOverlayHostingView = nil
        configuration.onClose()
        return yieldedFocus
    }

    func searchOverlayPanelId(for responder: NSResponder) -> UUID? {
        guard let overlay = searchOverlayHostingView,
              let view = responder.browserPortalOwningView,
              view.isDescendant(of: overlay) else {
            return nil
        }
        return objc_getAssociatedObject(overlay, &cmuxBrowserSearchOverlayPanelIdAssociationKey) as? UUID
    }

    /// Attach or re-raise the pane-interaction overlay for a WebView-backed browser
    /// panel. The overlay subscribes to `runtime.$active[panelId]` internally and
    /// shows/hides itself. Each call ensures the overlay sits ABOVE the WKWebView
    /// subview, which the portal re-adds on bind; otherwise a fresh bind would push
    /// the webView above the modal card.
    func setPaneInteraction(_ configuration: BrowserPortalAreaInteractionConfiguration?) {
        guard let configuration else {
            paneInteractionActivityCancellable = nil
            paneInteractionOverlay?.removeFromSuperview()
            paneInteractionOverlay = nil
            refreshInteractionLayersAndFocus(reason: "paneInteractionRemoved")
            return
        }

        if let existing = paneInteractionOverlay {
            let matches =
                existing.panelId == configuration.panelId &&
                existing.runtime === configuration.runtime
            if matches {
                // Re-raise to top — the WKWebView gets re-added on every bind, which
                // would otherwise cover the modal card.
                addSubview(existing, positioned: .above, relativeTo: nil)
                existing.frame = bounds
                refreshInteractionLayersAndFocus(reason: "paneInteractionReraise")
                return
            }
            // The portal kept a host for a runtime this panel no longer uses.
            CloseLog.overlayUnmounted(scope: "panel", workspace: nil, reason: "stale_runtime")
            existing.removeFromSuperview()
            paneInteractionOverlay = nil
        }

        let overlay = AreaInteractionOverlayHost(
            panelId: configuration.panelId,
            runtime: configuration.runtime
        )
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        addSubview(overlay, positioned: .above, relativeTo: nil)
        paneInteractionOverlay = overlay
        paneInteractionActivityCancellable = configuration.runtime.$active
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    self?.refreshInteractionLayersAndFocus(reason: "paneInteractionActivity")
                }
            }
        refreshInteractionLayersAndFocus(reason: "paneInteractionCreated")
    }

    @discardableResult
    func yieldSearchOverlayFocusIfOwned(by panelId: UUID, in window: NSWindow) -> Bool {
        guard let firstResponder = window.firstResponder,
              searchOverlayPanelId(for: firstResponder) == panelId else {
            return false
        }
        return window.makeFirstResponder(nil)
    }

    @discardableResult
    private func yieldOwnedFirstResponderIfNeeded(in window: NSWindow, reason: String) -> Bool {
        guard let firstResponder = window.firstResponder,
              let owningView = firstResponder.browserPortalOwningView,
              owningView === self || owningView.isDescendant(of: self) else {
            return false
        }
#if DEBUG
        dlog(
            "browser.slot.firstResponder.yield reason=\(reason) " +
            "slot=\(browserPortalDebugToken(self)) " +
            "responder=\(String(describing: type(of: firstResponder)))"
        )
#endif
        return window.makeFirstResponder(nil)
    }

    func pinHostedWebView(_ webView: WKWebView) {
        guard webView.superview === self else { return }

        let hasCompanionWKSubviews = Self.hasWebKitCompanionSubview(in: self, primaryWebView: webView)
        let needsPlainWebViewFrameReset =
            !hasCompanionWKSubviews &&
            Self.frameDiffersFromBounds(webView.frame, bounds: bounds)
        let needsFrameHosting =
            hostedWebView !== webView ||
            !hostedWebViewConstraints.isEmpty ||
            needsPlainWebViewFrameReset ||
            !webView.translatesAutoresizingMaskIntoConstraints ||
            webView.autoresizingMask != [.width, .height]
        guard needsFrameHosting else {
            needsLayout = true
            layoutSubtreeIfNeeded()
            companionOverlayHost?.updateCoveredViews(companionCoveredViews())
            refreshInteractionLayersAndFocus(reason: "hostedWebViewStable")
            return
        }

        NSLayoutConstraint.deactivate(hostedWebViewConstraints)
        hostedWebViewConstraints = []
        hostedWebView = webView
        // Attached Web Inspector mutates the moved WKWebView's frame directly.
        // Re-pin plain web views after cross-host reattach, but preserve the
        // WebKit-managed split frame when docked DevTools siblings are present.
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.width, .height]
        if !hasCompanionWKSubviews {
            webView.frame = bounds
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
        companionOverlayHost?.updateCoveredViews(companionCoveredViews())
        refreshInteractionLayersAndFocus(reason: "hostedWebViewPinned")
    }

    private static func frameDiffersFromBounds(_ frame: NSRect, bounds: NSRect, epsilon: CGFloat = 0.5) -> Bool {
        abs(frame.minX - bounds.minX) > epsilon ||
            abs(frame.minY - bounds.minY) > epsilon ||
            abs(frame.width - bounds.width) > epsilon ||
            abs(frame.height - bounds.height) > epsilon
    }

    private static func hasWebKitCompanionSubview(in host: NSView, primaryWebView: WKWebView) -> Bool {
        var stack = host.subviews.filter { $0 !== primaryWebView }
        while let current = stack.popLast() {
            if current.isDescendant(of: primaryWebView) {
                continue
            }
            if String(describing: type(of: current)).contains("WK") {
                return true
            }
            stack.append(contentsOf: current.subviews)
        }
        return false
    }

    func effectivePaneTopChromeHeight() -> CGFloat {
        paneTopChromeHeight
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        onHierarchyChanged?(self)
        if subview !== companionOverlayHost {
            companionOverlayHost?.updateCoveredViews(companionCoveredViews())
        }
        guard subview !== paneDropTargetView else { return }
        refreshInteractionLayersAndFocus(reason: "subviewAdded")
        // C11H-330: a web view that joins this slot after its flag's run
        // started brings the running bar here.
        if subview is WKWebView { FlagEvaporationController.shared.barHostDidMount() }
    }

    private var activeDropZone: DropZone? {
        portalDragDropZone ?? forwardedDropZone
    }

    private func overlayContainerView() -> NSView {
        superview ?? self
    }

    private func attachDropZoneOverlayIfNeeded() {
        let container = overlayContainerView()
        guard dropZoneOverlayView.superview !== container else { return }
        dropZoneOverlayView.removeFromSuperview()
        container.addSubview(dropZoneOverlayView, positioned: .above, relativeTo: nil)
    }

    private func applyResolvedDropZoneOverlay() {
        let resolvedZone = activeDropZone
        if resolvedZone != nil, (bounds.width <= 2 || bounds.height <= 2) {
            refreshInteractionLayersAndFocus(reason: "dropZoneTiny")
            return
        }

        let previousZone = displayedDropZone
        displayedDropZone = resolvedZone
        let previousFrame = dropZoneOverlayView.frame

        guard let zone = resolvedZone else {
            guard !dropZoneOverlayView.isHidden else {
                refreshInteractionLayersAndFocus(reason: "dropZoneAlreadyHidden")
                return
            }

            dropZoneOverlayAnimationGeneration &+= 1
            let animationGeneration = dropZoneOverlayAnimationGeneration
            dropZoneOverlayView.layer?.removeAllAnimations()
            refreshInteractionLayersAndFocus(reason: "dropZoneHiding")

            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                dropZoneOverlayView.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                guard let self else { return }
                guard self.dropZoneOverlayAnimationGeneration == animationGeneration else { return }
                guard self.displayedDropZone == nil else { return }
                self.dropZoneOverlayView.isHidden = true
                self.dropZoneOverlayView.alphaValue = 1
            }
            return
        }
        attachDropZoneOverlayIfNeeded()

        let targetFrame = dropZoneOverlayFrame(for: zone, in: bounds.size)
        let needsFrameUpdate = !Self.rectApproximatelyEqual(previousFrame, targetFrame)
        let zoneChanged = previousZone != zone

        if !dropZoneOverlayView.isHidden && !needsFrameUpdate && !zoneChanged {
            refreshInteractionLayersAndFocus(reason: "dropZoneStable")
            return
        }

        dropZoneOverlayAnimationGeneration &+= 1
        dropZoneOverlayView.layer?.removeAllAnimations()

        if dropZoneOverlayView.isHidden {
            applyDropZoneOverlayFrame(targetFrame)
            dropZoneOverlayView.alphaValue = 0
            dropZoneOverlayView.isHidden = false
            refreshInteractionLayersAndFocus(reason: "dropZoneRevealing")
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                dropZoneOverlayView.animator().alphaValue = 1
            }
            return
        }

        refreshInteractionLayersAndFocus(reason: "dropZoneUpdated")
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            if needsFrameUpdate {
                dropZoneOverlayView.animator().frame = targetFrame
            }
            if dropZoneOverlayView.alphaValue < 1 {
                dropZoneOverlayView.animator().alphaValue = 1
            }
        }
    }

    private func interactionLayerPriority(of view: NSView) -> Int {
        // C11H-330: the evaporation bar sits over the page, under every interaction layer.
        if let bar = evaporationBarMount.bar, view === bar { return 1 }
        if view === searchOverlayHostingView { return 2 }
        if view === companionOverlayHost { return 3 }
        if view === paneDropTargetView { return 4 }
        if view === paneInteractionOverlay { return 5 }
        return 0
    }

    /// Orders the slot's subviews by interaction layer, with no focus change.
    fileprivate func sortInteractionLayers() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        sortSubviews({ lhs, rhs, context in
            guard let context else { return .orderedSame }
            let slotView = Unmanaged<WindowBrowserSlotView>.fromOpaque(context).takeUnretainedValue()
            let lhsPriority = slotView.interactionLayerPriority(of: lhs)
            let rhsPriority = slotView.interactionLayerPriority(of: rhs)
            if lhsPriority == rhsPriority { return .orderedSame }
            return lhsPriority < rhsPriority ? .orderedAscending : .orderedDescending
        }, context: context)
    }

    private func refreshInteractionLayersAndFocus(reason: String) {
        guard !isRefreshingInteractionLayers else { return }
        isRefreshingInteractionLayers = true
        defer { isRefreshingInteractionLayers = false }

        if paneDropTargetView.superview !== self {
            addSubview(paneDropTargetView, positioned: .above, relativeTo: nil)
        }
        let overlayContainer = overlayContainerView()
        if dropZoneOverlayView.superview !== overlayContainer {
            attachDropZoneOverlayIfNeeded()
        } else if overlayContainer.subviews.last !== dropZoneOverlayView {
            overlayContainer.addSubview(dropZoneOverlayView, positioned: .above, relativeTo: nil)
        }

        sortInteractionLayers()

        if let paneInteractionOverlay, !paneInteractionOverlay.isHidden {
            _ = paneInteractionOverlay.requestKeyboardFocus(reason: "browserPortal.\(reason)")
        } else {
            _ = companionOverlayHost?.requestKeyboardFocus(reason: reason)
        }
    }

    private func companionCoveredViews() -> [NSView] {
        subviews.filter { view in
            if view === hostedWebView { return true }
            guard interactionLayerPriority(of: view) == 0 else { return false }
            var stack = [view]
            while let candidate = stack.popLast() {
                if String(describing: type(of: candidate)).contains("WK") {
                    return true
                }
                stack.append(contentsOf: candidate.subviews)
            }
            return false
        }
    }

    private func applyDropZoneOverlayFrame(_ frame: CGRect) {
        if Self.rectApproximatelyEqual(dropZoneOverlayView.frame, frame) { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropZoneOverlayView.frame = frame
        CATransaction.commit()
    }

    private func dropZoneOverlayFrame(for zone: DropZone, in size: CGSize) -> CGRect {
        let localFrame = BrowserAreaDropRouting.overlayFrame(
            for: zone,
            in: size,
            topChromeHeight: paneTopChromeHeight
        )
        guard let superview else { return localFrame }
        return superview.convert(localFrame, from: self)
    }

    private static func rectApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect, epsilon: CGFloat = 0.5) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= epsilon &&
            abs(lhs.origin.y - rhs.origin.y) <= epsilon &&
            abs(lhs.size.width - rhs.size.width) <= epsilon &&
            abs(lhs.size.height - rhs.size.height) <= epsilon
    }
}

@MainActor
final class WindowBrowserPortal: NSObject {
    private static let transientRecoveryRetryBudget: Int = 12

    private(set) weak var window: NSWindow?
    private let hostView = WindowBrowserHostView(frame: .zero)
    private let chromeOverlayView = PortalSplitDividerOverlayView(
        frame: .zero,
        occlusionPolicy: .touchingSegment
    )
    private weak var installedContainerView: NSView?
    private weak var installedReferenceView: NSView?
    private var hasDeferredFullSyncScheduled = false
    private var hasExternalGeometrySyncScheduled = false
    // Web views needing a deferred re-sync on the next scheduled tick. Mirrors
    // TerminalWindowPortal.dirtyHostedIds: the deferred pass touches only entries
    // marked here, so unrelated browsers don't re-sync (and re-render) on every
    // anchor-geometry callback in a multi-browser workspace.
    private var dirtyWebViewIds: Set<ObjectIdentifier> = []
    private var geometryObservers: [NSObjectProtocol] = []

    private struct Entry {
        weak var webView: WKWebView?
        weak var containerView: WindowBrowserSlotView?
        weak var anchorView: NSView?
        var visibleInUI: Bool
        var zPriority: Int
        var dropZone: DropZone?
        var paneDropContext: BrowserAreaDropContext?
        var searchOverlay: BrowserPortalSearchOverlayConfiguration?
        var companion: BrowserPortalCompanionConfiguration?
        var paneInteraction: BrowserPortalAreaInteractionConfiguration?
        var workspaceFrameStyle: PortalWorkspaceFrameStyle?
        var paneTopChromeHeight: CGFloat
        var transientRecoveryReason: String?
        var transientRecoveryRetriesRemaining: Int
    }

    private var entriesByWebViewId: [ObjectIdentifier: Entry] = [:]
    private var webViewByAnchorId: [ObjectIdentifier: ObjectIdentifier] = [:]

    init(window: NSWindow) {
        self.window = window
        super.init()
        hostView.wantsLayer = true
        hostView.layer?.masksToBounds = true
        hostView.translatesAutoresizingMaskIntoConstraints = true
        hostView.autoresizingMask = []
        chromeOverlayView.translatesAutoresizingMaskIntoConstraints = true
        chromeOverlayView.autoresizingMask = [.width, .height]
        chromeOverlayView.hostedFrameProvider = { [weak self] hostView in
            self?.hostedFramesForChromeOverlay(in: hostView) ?? []
        }
        chromeOverlayView.chromeSegmentProvider = { [weak self] hostView, dividerSegments in
            self?.workspaceFrameSegmentsForChromeOverlay(
                in: hostView,
                dividerSegments: dividerSegments
            ) ?? []
        }
        installGeometryObservers(for: window)
        _ = ensureInstalled()
    }

    static func shouldTreatSplitResizeAsExternalGeometry(
        _ splitView: NSSplitView,
        window: NSWindow,
        hostView: WindowBrowserHostView
    ) -> Bool {
        guard splitView.window === window else { return false }
        // WebKit's attached DevTools uses internal NSSplitView instances for the
        // side/bottom inspector layout. Those resizes are local to hosted content
        // and should not trigger a full portal re-sync/refresh pass.
        return !splitView.isDescendant(of: hostView)
    }

    private func installGeometryObservers(for window: NSWindow) {
        guard geometryObservers.isEmpty else { return }

        let center = NotificationCenter.default
        geometryObservers.append(center.addObserver(
            forName: NSWindow.didResizeNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleExternalGeometrySynchronize(trigger: "windowDidResize")
            }
        })
        geometryObservers.append(center.addObserver(
            forName: NSWindow.didEndLiveResizeNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleExternalGeometrySynchronize(trigger: "windowDidEndLiveResize")
            }
        })
        geometryObservers.append(center.addObserver(
            forName: NSSplitView.didResizeSubviewsNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self,
                      let splitView = notification.object as? NSSplitView,
                      let window = self.window,
                      Self.shouldTreatSplitResizeAsExternalGeometry(
                          splitView,
                          window: window,
                          hostView: self.hostView
                      ) else { return }
                self.scheduleExternalGeometrySynchronize(trigger: "splitViewDidResize")
            }
        })
    }

    private func removeGeometryObservers() {
        for observer in geometryObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        geometryObservers.removeAll()
    }

    private func scheduleExternalGeometrySynchronize(trigger: String) {
        guard !hasExternalGeometrySyncScheduled else { return }
        hasExternalGeometrySyncScheduled = true
        // Outside live resize / divider drags, defer one extra runloop turn so
        // SwiftUI/AppKit layout settles before the sync pass — otherwise the pass
        // reads mid-flight frames and a follow-up notification re-runs it, doubling
        // the per-change sync cost. Mirrors TerminalWindowPortal's twin.
        let isDragEvent = TerminalWindowPortalRegistry.isInteractiveGeometryResizeActive
        let requiresSettledLayout = !(hostView.inLiveResize || window?.inLiveResize == true || isDragEvent)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let performSync = {
                self.hasExternalGeometrySyncScheduled = false
                self.synchronizeAllEntriesFromExternalGeometryChange(trigger: trigger)
            }
            if requiresSettledLayout {
                DispatchQueue.main.async(execute: performSync)
            } else {
                performSync()
            }
        }
    }

    private func synchronizeAllEntriesFromExternalGeometryChange(trigger: String) {
        guard ensureInstalled() else { return }
        portalLog("browser.geom.external",
            "windowNumber=\(window?.windowNumber ?? -1) " +
            "trigger=\(trigger) " +
            "entryCount=\(entriesByWebViewId.count)"
        )
        installedContainerView?.layoutSubtreeIfNeeded()
        installedReferenceView?.layoutSubtreeIfNeeded()
        hostView.superview?.layoutSubtreeIfNeeded()
        hostView.layoutSubtreeIfNeeded()
        // See TerminalWindowPortal.hideOrphanEntriesIfNeeded for the rationale.
        // notes/launch-white-line-artifact.md tracks the bug this closes.
        hideOrphanEntriesIfNeeded()
        synchronizeAllWebViews(excluding: nil, source: "externalGeometry")

        for entry in entriesByWebViewId.values {
            guard let webView = entry.webView,
                  let containerView = entry.containerView,
                  !containerView.isHidden else { continue }
            guard webView.superview === containerView else { continue }
            invalidateHostedWebViewGeometry(
                webView,
                in: containerView,
                reason: "externalGeometry"
            )
        }
        chromeOverlayView.needsDisplay = true
    }

    /// Walk the registry once and hide any entry whose anchor has definitively
    /// left this window's view tree. See TerminalWindowPortal's twin for the
    /// "definitively" definition and rationale.
    @discardableResult
    private func hideOrphanEntriesIfNeeded() -> Bool {
        var didHide = false
        for webViewId in entriesByWebViewId.keys {
            guard var entry = entriesByWebViewId[webViewId] else { continue }
            let anchor = entry.anchorView
            let isOrphan: Bool
            if anchor == nil {
                isOrphan = true
            } else if let anchorWindow = anchor?.window, anchorWindow !== window {
                isOrphan = true
            } else {
                isOrphan = false
            }
            guard isOrphan else { continue }
            let wasContributing = entry.visibleInUI || (entry.containerView?.isHidden == false)
            guard wasContributing else { continue }

            entry.visibleInUI = false
            entriesByWebViewId[webViewId] = entry
            if entry.webView?.isKeepLive == true {
                // C11-324: keep-live parks the slot instead of hiding it.
                synchronizeWebView(withId: webViewId, source: "orphanKeepLive")
                continue
            }
            entry.containerView?.isHidden = true
            didHide = true
            let anchorWindowDesc: String
            if anchor == nil {
                anchorWindowDesc = "deallocated"
            } else if anchor?.window === nil {
                anchorWindowDesc = "nil"
            } else if anchor?.window === window {
                anchorWindowDesc = "self"
            } else {
                anchorWindowDesc = "other"
            }
            portalLog("browser.orphan.hide",
                "webViewId=\(portalLogToken(webViewId)) " +
                "anchor=\(portalLogToken(anchor)) anchorWindow=\(anchorWindowDesc)"
            )
#if DEBUG
            dlog(
                "browser.portal.orphan.hide web=\(browserPortalDebugToken(entry.webView)) " +
                "anchor=\(browserPortalDebugToken(anchor)) anchorWindow=\(anchorWindowDesc)"
            )
#endif
            // C11-134: orphaned portal entries signal teardown/remount churn —
            // the shape we need visible in Sentry hang reports.
            sentryBreadcrumb("portal.orphan.hide", category: "portal", data: [
                "layer": "browser",
                "anchor": anchorWindowDesc,
                "entryCount": entriesByWebViewId.count,
            ])
        }
        return didHide
    }

    private func ensureChromeOverlayOnTop() {
        if chromeOverlayView.superview !== hostView {
            chromeOverlayView.frame = hostView.bounds
            hostView.addSubview(chromeOverlayView, positioned: .above, relativeTo: nil)
        } else if hostView.subviews.last !== chromeOverlayView {
            hostView.addSubview(chromeOverlayView, positioned: .above, relativeTo: nil)
        }

        if !Self.rectApproximatelyEqual(chromeOverlayView.frame, hostView.bounds) {
            chromeOverlayView.frame = hostView.bounds
        }
        chromeOverlayView.needsDisplay = true
    }

    private func hostedFramesForChromeOverlay(in hostView: NSView) -> [NSRect] {
        entriesByWebViewId.values.compactMap { entry in
            guard entry.visibleInUI,
                  let containerView = entry.containerView,
                  !containerView.isHidden,
                  containerView.superview === hostView else {
                return nil
            }
            return containerView.frame
        }
    }

    private func workspaceFrameSegmentsForChromeOverlay(
        in hostView: NSView,
        dividerSegments: [PortalChromeOverlayDividerSegment]
    ) -> [PortalChromeOverlaySegment] {
        let hostBounds = hostView.bounds
        guard hostBounds.width > 1, hostBounds.height > 1 else { return [] }

        let windowCorners = PortalWindowCorners(window: window, hostView: hostView)
        var segments: [PortalChromeOverlaySegment] = []
        for entry in entriesByWebViewId.values {
            guard entry.visibleInUI,
                  let style = entry.workspaceFrameStyle,
                  let containerView = entry.containerView,
                  !containerView.isHidden,
                  containerView.superview === hostView,
                  // Belt-and-suspenders: see TerminalWindowPortal twin and
                  // notes/launch-white-line-artifact.md.
                  let anchor = entry.anchorView,
                  anchor.window === window,
                  let color = PortalWorkspaceFrameOverlay.color(from: style) else {
                continue
            }

            PortalWorkspaceFrameOverlay.appendWorkspaceFrameSegments(
                for: containerView.frame,
                hostBounds: hostBounds,
                style: style,
                color: color,
                dividerSegments: dividerSegments,
                windowCorners: windowCorners,
                into: &segments
            )
        }
        // The terminal overlay draws every area frame, below this host; redraw
        // the parts a web view covers.
        if AreaFrameRegistry.hasAnchors {
            segments.append(contentsOf: AreaFrameRegistry.segments(
                in: hostView,
                clipRects: hostedFramesForChromeOverlay(in: hostView)
            ))
        }
        return segments
    }

    @discardableResult
    private func ensureInstalled() -> Bool {
        guard let window else { return false }
        guard let (container, reference) = installationTarget(for: window) else { return false }
        let placementReference = preferredHostPlacementReference(in: container, fallback: reference)

        if hostView.superview !== container ||
            installedContainerView !== container ||
            installedReferenceView !== reference {
            hostView.removeFromSuperview()
            container.addSubview(hostView, positioned: .above, relativeTo: placementReference)
            installedContainerView = container
            installedReferenceView = reference
        } else {
            let aboveReference = Self.isView(hostView, above: reference, in: container)
            let abovePlacementReference = placementReference === reference
                || Self.isView(hostView, above: placementReference, in: container)
            if !aboveReference || !abovePlacementReference {
                container.addSubview(hostView, positioned: .above, relativeTo: placementReference)
            }
        }

        synchronizeHostFrameToReference()
        ensureChromeOverlayOnTop()
        return true
    }

    @discardableResult
    private func synchronizeHostFrameToReference() -> Bool {
        guard let container = installedContainerView,
              let reference = installedReferenceView else {
            return false
        }
        let frameInContainer = container.convert(reference.bounds, from: reference)
        let hasFiniteFrame =
            frameInContainer.origin.x.isFinite &&
            frameInContainer.origin.y.isFinite &&
            frameInContainer.size.width.isFinite &&
            frameInContainer.size.height.isFinite
        guard hasFiniteFrame else { return false }

        if !Self.rectApproximatelyEqual(hostView.frame, frameInContainer) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostView.frame = frameInContainer
            CATransaction.commit()
#if DEBUG
            dlog(
                "browser.portal.hostFrame.update host=\(browserPortalDebugToken(hostView)) " +
                "frame=\(browserPortalDebugFrame(frameInContainer))"
            )
#endif
        }
        return frameInContainer.width > 1 && frameInContainer.height > 1
    }

    private func installationTarget(for window: NSWindow) -> (container: NSView, reference: NSView)? {
        guard let contentView = window.contentView else { return nil }

        if contentView.className == "NSGlassEffectView",
           let foreground = contentView.subviews.first(where: { $0 !== hostView }) {
            return (contentView, foreground)
        }

        guard let themeFrame = contentView.superview else { return nil }
        return (themeFrame, contentView)
    }

    private static func isHiddenOrAncestorHidden(_ view: NSView) -> Bool {
        if view.isHidden { return true }
        var current = view.superview
        while let v = current {
            if v.isHidden { return true }
            current = v.superview
        }
        return false
    }

    private static func rectApproximatelyEqual(_ lhs: NSRect, _ rhs: NSRect, epsilon: CGFloat = 0.01) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= epsilon &&
            abs(lhs.origin.y - rhs.origin.y) <= epsilon &&
            abs(lhs.size.width - rhs.size.width) <= epsilon &&
            abs(lhs.size.height - rhs.size.height) <= epsilon
    }

    private static func pixelSnappedRect(_ rect: NSRect, in view: NSView) -> NSRect {
        guard rect.origin.x.isFinite,
              rect.origin.y.isFinite,
              rect.size.width.isFinite,
              rect.size.height.isFinite else {
            return rect
        }
        let scale = max(1.0, view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1.0)
        func snap(_ value: CGFloat) -> CGFloat {
            (value * scale).rounded(.toNearestOrAwayFromZero) / scale
        }
        return NSRect(
            x: snap(rect.origin.x),
            y: snap(rect.origin.y),
            width: max(0, snap(rect.size.width)),
            height: max(0, snap(rect.size.height))
        )
    }

    private static func searchOverlayConfigurationsEquivalent(
        _ lhs: BrowserPortalSearchOverlayConfiguration?,
        _ rhs: BrowserPortalSearchOverlayConfiguration?
    ) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            return lhs.panelId == rhs.panelId &&
                lhs.searchState === rhs.searchState &&
                lhs.focusRequestGeneration == rhs.focusRequestGeneration
        default:
            return false
        }
    }

    /// Convert an anchor view's bounds to window coordinates while honoring ancestor clipping.
    /// SwiftUI/AppKit hosting layers can briefly report an anchor bounds rect larger than the
    /// visible split pane during rearrangement; intersecting through ancestor bounds keeps the
    /// portal locked to the pane the user can actually see.
    private func effectiveAnchorFrameInWindow(for anchorView: NSView) -> NSRect {
        var frameInWindow = anchorView.convert(anchorView.bounds, to: nil)
        var current = anchorView.superview
        while let ancestor = current {
            let ancestorBoundsInWindow = ancestor.convert(ancestor.bounds, to: nil)
            let finiteAncestorBounds =
                ancestorBoundsInWindow.origin.x.isFinite &&
                ancestorBoundsInWindow.origin.y.isFinite &&
                ancestorBoundsInWindow.size.width.isFinite &&
                ancestorBoundsInWindow.size.height.isFinite
            if finiteAncestorBounds {
                frameInWindow = frameInWindow.intersection(ancestorBoundsInWindow)
                if frameInWindow.isNull { return .zero }
            }
            if ancestor === installedReferenceView { break }
            current = ancestor.superview
        }
        return frameInWindow
    }

    private static func frameExtendsOutsideBounds(_ frame: NSRect, bounds: NSRect, epsilon: CGFloat = 0.5) -> Bool {
        frame.minX < bounds.minX - epsilon ||
            frame.minY < bounds.minY - epsilon ||
            frame.maxX > bounds.maxX + epsilon ||
            frame.maxY > bounds.maxY + epsilon
    }

    private static func hasVisibleInspectorDescendant(in root: NSView) -> Bool {
        var stack: [NSView] = [root]
        while let current = stack.popLast() {
            if current !== root {
                let className = String(describing: type(of: current))
                if className.contains("WKInspector"),
                   !current.isHidden,
                   current.alphaValue > 0,
                   current.frame.width > 1,
                   current.frame.height > 1 {
                    return true
                }
            }
            stack.append(contentsOf: current.subviews)
        }
        return false
    }

    private static func inferredBottomDockedInspectorFrame(
        in containerView: NSView,
        primaryWebView: WKWebView,
        epsilon: CGFloat = 1
    ) -> NSRect? {
        let pageFrame = primaryWebView.frame
        let containerBounds = containerView.bounds

        let candidates = containerView.subviews.compactMap { candidate -> NSRect? in
            guard candidate !== primaryWebView else { return nil }
            guard hasVisibleInspectorDescendant(in: candidate) else { return nil }

            let frame = candidate.frame
            guard frame.width > 1, frame.height > 1 else { return nil }
            let overlapWidth = min(pageFrame.maxX, frame.maxX) - max(pageFrame.minX, frame.minX)
            guard overlapWidth > min(pageFrame.width, frame.width) * 0.7 else { return nil }
            guard frame.minY <= containerBounds.minY + epsilon else { return nil }
            guard frame.maxY <= pageFrame.minY + epsilon else { return nil }
            return frame
        }

        return candidates.max(by: { $0.height < $1.height })
    }

    private static func repairedBottomDockedPageFrame(
        in containerView: NSView,
        primaryWebView: WKWebView,
        epsilon: CGFloat = 0.5
    ) -> NSRect? {
        let pageFrame = primaryWebView.frame
        let containerBounds = containerView.bounds
        guard frameExtendsOutsideBounds(pageFrame, bounds: containerBounds, epsilon: epsilon),
              let inspectorFrame = inferredBottomDockedInspectorFrame(
                  in: containerView,
                  primaryWebView: primaryWebView
              ) else {
            return nil
        }

        return NSRect(
            x: containerBounds.minX,
            y: inspectorFrame.maxY,
            width: containerBounds.width,
            height: max(0, containerBounds.maxY - inspectorFrame.maxY)
        )
    }

#if DEBUG
    private static func inspectorSubviewCount(in root: NSView) -> Int {
        var stack: [NSView] = [root]
        var count = 0
        while let current = stack.popLast() {
            for subview in current.subviews {
                if String(describing: type(of: subview)).contains("WKInspector") {
                    count += 1
                }
                stack.append(subview)
            }
        }
        return count
    }
#endif

    private static func isView(_ view: NSView, above reference: NSView, in container: NSView) -> Bool {
        guard let viewIndex = container.subviews.firstIndex(of: view),
              let referenceIndex = container.subviews.firstIndex(of: reference) else {
            return false
        }
        return viewIndex > referenceIndex
    }

    private func preferredHostPlacementReference(in container: NSView, fallback reference: NSView) -> NSView {
        container.subviews.last(where: {
            $0 !== hostView && ($0 === reference || $0 is WindowTerminalHostView)
        }) ?? reference
    }

    private func ensureContainerView(for entry: Entry, webView: WKWebView) -> WindowBrowserSlotView {
        if let existing = entry.containerView {
            existing.setPaneDropContext(entry.paneDropContext)
            existing.setSearchOverlay(entry.searchOverlay)
            existing.setCompanion(entry.companion)
            existing.setPaneInteraction(entry.paneInteraction)
            existing.setPaneTopChromeHeight(entry.paneTopChromeHeight)
            return existing
        }
        let created = WindowBrowserSlotView(frame: .zero)
        created.setPaneDropContext(entry.paneDropContext)
        created.setSearchOverlay(entry.searchOverlay)
        created.setCompanion(entry.companion)
        created.setPaneInteraction(entry.paneInteraction)
        created.setPaneTopChromeHeight(entry.paneTopChromeHeight)
#if DEBUG
        dlog(
            "browser.portal.container.create web=\(browserPortalDebugToken(webView)) " +
            "container=\(browserPortalDebugToken(created))"
        )
#endif
        return created
    }

    private func runHostedWebViewRefreshPass(
        _ webView: WKWebView,
        in containerView: WindowBrowserSlotView,
        reason: String,
        phase: String,
        reattachRenderingState: Bool
    ) {
        guard !containerView.isHidden else { return }
        guard !containerView.isHostedInspectorDividerDragActive else {
#if DEBUG
            dlog(
                "browser.portal.refresh.skip web=\(browserPortalDebugToken(webView)) " +
                "container=\(browserPortalDebugToken(containerView)) reason=\(reason) phase=\(phase) " +
                "drag=1 reattach=\(reattachRenderingState ? 1 : 0)"
            )
#endif
            return
        }

        containerView.needsLayout = true
        containerView.needsDisplay = true
        containerView.setNeedsDisplay(containerView.bounds)

        if let scrollView = webView.enclosingScrollView {
            scrollView.needsLayout = true
            scrollView.needsDisplay = true
            scrollView.setNeedsDisplay(scrollView.bounds)
            scrollView.contentView.needsLayout = true
            scrollView.contentView.needsDisplay = true
        }

        webView.needsLayout = true
        webView.needsDisplay = true
        webView.setNeedsDisplay(webView.bounds)

        // The immediate/geometry passes may run inside a SwiftUI update. Leave
        // AppKit to draw; only the queued presentation turn may flush layout.
        if phase == "async" {
            containerView.layoutSubtreeIfNeeded()
            webView.enclosingScrollView?.layoutSubtreeIfNeeded()
            webView.layoutSubtreeIfNeeded()
        }
        if reattachRenderingState {
            webView.browserPortalReattachRenderingState(reason: "\(reason):\(phase)")
        }
#if DEBUG
        dlog(
            "\(reattachRenderingState ? "browser.portal.refresh" : "browser.portal.invalidate") " +
            "web=\(browserPortalDebugToken(webView)) " +
            "container=\(browserPortalDebugToken(containerView)) reason=\(reason) " +
            "phase=\(phase) frame=\(browserPortalDebugFrame(containerView.frame))"
        )
#endif
    }

    private func invalidateHostedWebViewGeometry(
        _ webView: WKWebView,
        in containerView: WindowBrowserSlotView,
        reason: String
    ) {
        runHostedWebViewRefreshPass(
            webView,
            in: containerView,
            reason: reason,
            phase: "geometry",
            reattachRenderingState: false
        )
    }

    private func refreshHostedWebViewPresentation(
        _ webView: WKWebView,
        in containerView: WindowBrowserSlotView,
        reason: String
    ) {
        guard !containerView.isHidden else { return }

        runHostedWebViewRefreshPass(
            webView,
            in: containerView,
            reason: reason,
            phase: "immediate",
            reattachRenderingState: true
        )
        DispatchQueue.main.async { [weak self, weak webView, weak containerView] in
            guard let self, let webView, let containerView else { return }
            self.runHostedWebViewRefreshPass(
                webView,
                in: containerView,
                reason: reason,
                phase: "async",
                reattachRenderingState: true
            )
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self, weak webView, weak containerView] in
            guard let self, let webView, let containerView else { return }
            self.runHostedWebViewRefreshPass(
                webView,
                in: containerView,
                reason: reason,
                phase: "delayed",
                reattachRenderingState: true
            )
        }
    }

    private enum HostedWebViewPresentationUpdateKind {
        case none
        case geometryOnly
        case refresh

        private static let geometryOnlyReasons: Set<String> = [
            "frame",
            "bounds",
            "webFrame",
            "webFrameBottomDock",
        ]

        private static let refreshReasons: Set<String> = [
            "syncAttachContainer",
            "syncAttachWebView",
            "reveal",
            "transientRecovery",
            "anchor",
        ]

        static func resolve(reasons: [String]) -> Self {
            guard !reasons.isEmpty else { return .none }
            let reasonSet = Set(reasons)
            if !reasonSet.isDisjoint(with: Self.refreshReasons) {
                return .refresh
            }
            if reasonSet.isSubset(of: Self.geometryOnlyReasons) {
                return .geometryOnly
            }
            return .refresh
        }
    }

    private func moveWebKitRelatedSubviewsIfNeeded(
        from sourceSuperview: NSView,
        to containerView: WindowBrowserSlotView,
        primaryWebView: WKWebView,
        reason: String
    ) {
        guard sourceSuperview !== containerView else { return }
        // When Web Inspector is docked, WebKit can inject companion WK* subviews
        // next to the primary WKWebView. Move those with the web view so inspector
        // UI state does not get orphaned in the old host during split churn.
        let relatedSubviews = sourceSuperview.subviews.filter { view in
            if view === primaryWebView { return true }
            let className = String(describing: type(of: view))
            guard className.contains("WK") else { return false }
            if className.contains("WKInspector") {
                return !view.isHidden && view.alphaValue > 0 && view.frame.width > 1 && view.frame.height > 1
            }
            return true
        }
        guard !relatedSubviews.isEmpty else { return }
#if DEBUG
        dlog(
            "browser.portal.reparent.batch reason=\(reason) source=\(browserPortalDebugToken(sourceSuperview)) " +
            "container=\(browserPortalDebugToken(containerView)) count=\(relatedSubviews.count) " +
            "sourceType=\(String(describing: type(of: sourceSuperview))) targetType=\(String(describing: type(of: containerView))) " +
            "sourceFlipped=\(sourceSuperview.isFlipped ? 1 : 0) targetFlipped=\(containerView.isFlipped ? 1 : 0) " +
            "sourceBounds=\(browserPortalDebugFrame(sourceSuperview.bounds)) targetBounds=\(browserPortalDebugFrame(containerView.bounds))"
        )
#endif
        for view in relatedSubviews {
            let frameInWindow = sourceSuperview.convert(view.frame, to: nil)
            let className = String(describing: type(of: view))
            view.removeFromSuperview()
            containerView.addSubview(view, positioned: .above, relativeTo: nil)
            let convertedFrame = containerView.convert(frameInWindow, from: nil)
            view.frame = convertedFrame
#if DEBUG
            dlog(
                "browser.portal.reparent.batch.item reason=\(reason) class=\(className) " +
                "view=\(browserPortalDebugToken(view)) frameInWindow=\(browserPortalDebugFrame(frameInWindow)) " +
                "converted=\(browserPortalDebugFrame(convertedFrame))"
            )
#endif
        }
    }

    func detachWebView(withId webViewId: ObjectIdentifier) {
        guard let entry = entriesByWebViewId.removeValue(forKey: webViewId) else { return }
        dirtyWebViewIds.remove(webViewId)
        if let anchor = entry.anchorView {
            webViewByAnchorId.removeValue(forKey: ObjectIdentifier(anchor))
        }
        portalLog("browser.detach",
            "webViewId=\(portalLogToken(webViewId)) " +
            "anchorId=\(portalLogToken(entry.anchorView.map(ObjectIdentifier.init))) " +
            "entryCount=\(entriesByWebViewId.count)"
        )
#if DEBUG
        let hadContainerSuperview = (entry.containerView?.superview === hostView) ? 1 : 0
        let hadWebSuperview = entry.webView?.superview == nil ? 0 : 1
        dlog(
            "browser.portal.detach web=\(browserPortalDebugToken(entry.webView)) " +
            "container=\(browserPortalDebugToken(entry.containerView)) " +
            "anchor=\(browserPortalDebugToken(entry.anchorView)) " +
            "hadContainerSuperview=\(hadContainerSuperview) hadWebSuperview=\(hadWebSuperview)"
        )
#endif
        entry.containerView?.setCompanion(nil)
        entry.webView?.browserPortalNotifyHidden(reason: "detach")
        entry.webView?.removeFromSuperview()
        entry.containerView?.removeFromSuperview()
    }

    /// Update the visibleInUI/zPriority state on an existing entry without rebinding.
    /// Used when a bind is deferred (host not yet in window) so stale portal syncs
    /// do not keep an old anchor visible.
    func updateEntryVisibility(forWebViewId webViewId: ObjectIdentifier, visibleInUI: Bool, zPriority: Int) {
        guard var entry = entriesByWebViewId[webViewId] else { return }
        guard entry.visibleInUI != visibleInUI || entry.zPriority != zPriority else { return }
        entry.visibleInUI = visibleInUI
        entry.zPriority = zPriority
        entriesByWebViewId[webViewId] = entry
        chromeOverlayView.needsDisplay = true
    }

    func isWebViewBoundToAnchor(withId webViewId: ObjectIdentifier, anchorView: NSView) -> Bool {
        guard let entry = entriesByWebViewId[webViewId],
              let boundAnchor = entry.anchorView else { return false }
        return boundAnchor === anchorView
    }

    func hideWebView(withId webViewId: ObjectIdentifier, source: String = "externalHide") {
        guard var entry = entriesByWebViewId[webViewId] else { return }
        entry.visibleInUI = false
        entry.zPriority = 0
        entriesByWebViewId[webViewId] = entry
        chromeOverlayView.needsDisplay = true
        synchronizeWebView(withId: webViewId, source: source)
    }

    /// C11-527: discard whatever the chrome overlay last painted. It sits above the
    /// terminal portal, so a stale divider here covers terminals until a full redraw.
    func invalidateChromeOverlay() {
#if DEBUG
        overlayInvalidationCountForTesting += 1
#endif
        chromeOverlayView.needsDisplay = true
    }

    /// An area frame's state, theme or geometry changed (`AreaFrameRegistry`).
    func invalidateAreaFrames() {
        chromeOverlayView.needsDisplay = true
    }

#if DEBUG
    @discardableResult
    func ensureInstalledForTesting() -> Bool { ensureInstalled() }

    private(set) var overlayInvalidationCountForTesting = 0
#endif

    func updateWorkspaceFrameStyle(
        forWebViewId webViewId: ObjectIdentifier,
        style: PortalWorkspaceFrameStyle?
    ) {
        guard var entry = entriesByWebViewId[webViewId] else { return }
        guard entry.workspaceFrameStyle != style else { return }
        entry.workspaceFrameStyle = style
        entriesByWebViewId[webViewId] = entry
        chromeOverlayView.needsDisplay = true
    }

    func updateDropZoneOverlay(forWebViewId webViewId: ObjectIdentifier, zone: DropZone?) {
        guard var entry = entriesByWebViewId[webViewId] else { return }
        guard entry.dropZone != zone else { return }
        entry.dropZone = zone
        entriesByWebViewId[webViewId] = entry
        entry.containerView?.setDropZoneOverlay(zone: zone)
    }

    func updatePaneDropContext(forWebViewId webViewId: ObjectIdentifier, context: BrowserAreaDropContext?) {
        guard var entry = entriesByWebViewId[webViewId] else { return }
        guard entry.paneDropContext != context else { return }
        entry.paneDropContext = context
        entriesByWebViewId[webViewId] = entry
        entry.containerView?.setPaneDropContext(context)
    }

    func updateSearchOverlay(
        forWebViewId webViewId: ObjectIdentifier,
        configuration: BrowserPortalSearchOverlayConfiguration?
    ) {
        guard var entry = entriesByWebViewId[webViewId] else { return }
        guard !Self.searchOverlayConfigurationsEquivalent(entry.searchOverlay, configuration) else { return }
        entry.searchOverlay = configuration
        entriesByWebViewId[webViewId] = entry
        entry.containerView?.setSearchOverlay(configuration)
    }

    func updateCompanion(
        forWebViewId webViewId: ObjectIdentifier,
        configuration: BrowserPortalCompanionConfiguration?
    ) {
        guard var entry = entriesByWebViewId[webViewId] else { return }
        let searchOverlayToClose: BrowserPortalSearchOverlayConfiguration?
        if configuration?.state.blocksWebContent == true,
           let searchOverlay = entry.searchOverlay {
            entry.searchOverlay = nil
            searchOverlayToClose = searchOverlay
        } else {
            searchOverlayToClose = nil
        }
        entry.companion = configuration
        entriesByWebViewId[webViewId] = entry
        if let containerView = entriesByWebViewId[webViewId]?.containerView {
            // Let the slot close/yield its live search overlay so it can carry
            // a same-pane focus claim into the veil without stealing focus
            // from unrelated panes.
            containerView.setCompanion(configuration)
        } else {
            searchOverlayToClose?.onClose()
        }
    }

    func updatePaneInteraction(
        forWebViewId webViewId: ObjectIdentifier,
        configuration: BrowserPortalAreaInteractionConfiguration?
    ) {
        guard var entry = entriesByWebViewId[webViewId] else { return }
        entry.paneInteraction = configuration
        entriesByWebViewId[webViewId] = entry
        // Always forward — each call re-raises the overlay above the WKWebView that
        // portal.bind() puts on top on every bind pass.
        entry.containerView?.setPaneInteraction(configuration)
    }

    func searchOverlayPanelId(for responder: NSResponder) -> UUID? {
        for entry in entriesByWebViewId.values {
            if let panelId = entry.containerView?.searchOverlayPanelId(for: responder) {
                return panelId
            }
        }
        return nil
    }

    @discardableResult
    func yieldSearchOverlayFocusIfOwned(by panelId: UUID) -> Bool {
        guard let window else { return false }
        for entry in entriesByWebViewId.values {
            if entry.containerView?.yieldSearchOverlayFocusIfOwned(by: panelId, in: window) == true {
                return true
            }
        }
        return false
    }

    func updatePaneTopChromeHeight(forWebViewId webViewId: ObjectIdentifier, height: CGFloat) {
        guard var entry = entriesByWebViewId[webViewId] else { return }
        let resolvedHeight = max(0, height)
        guard abs(entry.paneTopChromeHeight - resolvedHeight) > 0.5 else { return }
        entry.paneTopChromeHeight = resolvedHeight
        entriesByWebViewId[webViewId] = entry
        entry.containerView?.setPaneTopChromeHeight(resolvedHeight)
    }

    func forceRefreshWebView(withId webViewId: ObjectIdentifier, reason: String) {
        guard ensureInstalled() else { return }
        synchronizeWebView(
            withId: webViewId,
            source: "forceRefresh",
            forcePresentationRefresh: true
        )
        guard let entry = entriesByWebViewId[webViewId],
              let webView = entry.webView,
              let containerView = entry.containerView,
              !containerView.isHidden else {
            return
        }
        refreshHostedWebViewPresentation(
            webView,
            in: containerView,
            reason: reason
        )
    }

    func bind(webView: WKWebView, to anchorView: NSView, visibleInUI: Bool, zPriority: Int = 0) {
        guard ensureInstalled() else { return }

        let webViewId = ObjectIdentifier(webView)
        let anchorId = ObjectIdentifier(anchorView)
        let previousEntry = entriesByWebViewId[webViewId]
        portalLog("browser.bind.before",
            "webViewId=\(portalLogToken(webViewId)) " +
            "anchorId=\(portalLogToken(anchorId)) " +
            "anchorWindowNumber=\(anchorView.window?.windowNumber ?? -1) " +
            "visibleInUI=\(visibleInUI ? 1 : 0) " +
            "prevAnchorId=\(portalLogToken(previousEntry?.anchorView.map(ObjectIdentifier.init))) " +
            "entryCount=\(entriesByWebViewId.count)"
        )
        let containerView = ensureContainerView(
            for: previousEntry ?? Entry(
                webView: nil,
                containerView: nil,
                anchorView: nil,
                visibleInUI: false,
                zPriority: 0,
                dropZone: nil,
                paneDropContext: nil,
                searchOverlay: nil,
                companion: nil,
                paneInteraction: nil,
                workspaceFrameStyle: nil,
                paneTopChromeHeight: 0,
                transientRecoveryReason: nil,
                transientRecoveryRetriesRemaining: 0
            ),
            webView: webView
        )

        if let previousWebViewId = webViewByAnchorId[anchorId], previousWebViewId != webViewId {
#if DEBUG
            let previousToken = entriesByWebViewId[previousWebViewId]
                .map { browserPortalDebugToken($0.webView) }
                ?? String(describing: previousWebViewId)
            dlog(
                "browser.portal.bind.replace anchor=\(browserPortalDebugToken(anchorView)) " +
                "oldWeb=\(previousToken) newWeb=\(browserPortalDebugToken(webView))"
            )
#endif
            detachWebView(withId: previousWebViewId)
        }

        if let oldEntry = entriesByWebViewId[webViewId],
           let oldAnchor = oldEntry.anchorView,
           oldAnchor !== anchorView {
            webViewByAnchorId.removeValue(forKey: ObjectIdentifier(oldAnchor))
        }

        webViewByAnchorId[anchorId] = webViewId
        entriesByWebViewId[webViewId] = Entry(
            webView: webView,
            containerView: containerView,
            anchorView: anchorView,
            visibleInUI: visibleInUI,
            zPriority: zPriority,
            dropZone: previousEntry?.dropZone,
            paneDropContext: previousEntry?.paneDropContext,
            searchOverlay: previousEntry?.searchOverlay,
            companion: previousEntry?.companion,
            paneInteraction: previousEntry?.paneInteraction,
            workspaceFrameStyle: previousEntry?.workspaceFrameStyle,
            paneTopChromeHeight: previousEntry?.paneTopChromeHeight ?? 0,
            transientRecoveryReason: previousEntry?.transientRecoveryReason,
            transientRecoveryRetriesRemaining: previousEntry?.transientRecoveryRetriesRemaining ?? 0
        )

        let didChangeAnchor: Bool = {
            guard let previousAnchor = previousEntry?.anchorView else { return true }
            return previousAnchor !== anchorView
        }()
        let becameVisible = (previousEntry?.visibleInUI ?? false) == false && visibleInUI
        let priorityIncreased = zPriority > (previousEntry?.zPriority ?? Int.min)
#if DEBUG
        if previousEntry == nil ||
            didChangeAnchor ||
            becameVisible ||
            priorityIncreased ||
            webView.superview !== containerView ||
            containerView.superview !== hostView {
            dlog(
                "browser.portal.bind web=\(browserPortalDebugToken(webView)) " +
                "container=\(browserPortalDebugToken(containerView)) " +
                "anchor=\(browserPortalDebugToken(anchorView)) prevAnchor=\(browserPortalDebugToken(previousEntry?.anchorView)) " +
                "visible=\(visibleInUI ? 1 : 0) prevVisible=\((previousEntry?.visibleInUI ?? false) ? 1 : 0) " +
                "z=\(zPriority) prevZ=\(previousEntry?.zPriority ?? Int.min)"
            )
        }
#endif

        if webView.superview !== containerView {
#if DEBUG
            dlog(
                "browser.portal.reparent web=\(browserPortalDebugToken(webView)) " +
                "reason=attachContainer super=\(browserPortalDebugToken(webView.superview)) " +
                "container=\(browserPortalDebugToken(containerView))"
            )
#endif
            if let sourceSuperview = webView.superview {
                moveWebKitRelatedSubviewsIfNeeded(
                    from: sourceSuperview,
                    to: containerView,
                    primaryWebView: webView,
                    reason: "bind.attachContainer"
                )
            } else {
                containerView.addSubview(webView, positioned: .above, relativeTo: nil)
            }
            containerView.pinHostedWebView(webView)
            webView.needsLayout = true
            webView.layoutSubtreeIfNeeded()
        } else {
            containerView.pinHostedWebView(webView)
        }

        if containerView.superview !== hostView {
#if DEBUG
            dlog(
                "browser.portal.reparent container=\(browserPortalDebugToken(containerView)) " +
                "reason=attach super=\(browserPortalDebugToken(containerView.superview))"
            )
#endif
            hostView.addSubview(containerView, positioned: .above, relativeTo: nil)
        } else if (becameVisible || priorityIncreased), hostView.subviews.last !== containerView {
#if DEBUG
            dlog(
                "browser.portal.reparent container=\(browserPortalDebugToken(containerView)) reason=raise " +
                "didChangeAnchor=\(didChangeAnchor ? 1 : 0) becameVisible=\(becameVisible ? 1 : 0) " +
                "priorityIncreased=\(priorityIncreased ? 1 : 0)"
            )
#endif
            hostView.addSubview(containerView, positioned: .above, relativeTo: nil)
        }

        synchronizeWebView(
            withId: webViewId,
            source: "bind",
            forcePresentationRefresh: didChangeAnchor
        )
        // Re-check this web view on the next tick — the bind just reparented/resized
        // it and ancestor layout may still settle. Other entries are unaffected.
        dirtyWebViewIds.insert(webViewId)
        scheduleDeferredFullSynchronizeAll()
        pruneDeadEntries()

        portalLog("browser.bind.after",
            "webViewId=\(portalLogToken(webViewId)) " +
            "anchorId=\(portalLogToken(anchorId)) " +
            "seededFrame=\(portalLogFrame(containerView.frame)) " +
            "containerInHostView=\(containerView.superview === hostView ? 1 : 0) " +
            "entryCount=\(entriesByWebViewId.count)"
        )
    }

    func synchronizeWebViewForAnchor(_ anchorView: NSView) {
        pruneDeadEntries()
        let anchorId = ObjectIdentifier(anchorView)
        let primaryWebViewId = webViewByAnchorId[anchorId]
        if let primaryWebViewId {
            synchronizeWebView(withId: primaryWebViewId, source: "anchorPrimary")
        }

        synchronizeAllWebViews(excluding: primaryWebViewId, source: "anchorSecondary")
        // Only the primary web view (whose anchor moved) needs a deferred re-check
        // after layout settles; the others were just synchronized inline above.
        if let primaryWebViewId {
            dirtyWebViewIds.insert(primaryWebViewId)
        }
        scheduleDeferredFullSynchronizeAll()
    }

    private func scheduleDeferredFullSynchronizeAll() {
        guard !hasDeferredFullSyncScheduled else { return }
        hasDeferredFullSyncScheduled = true
#if DEBUG
        dlog("browser.portal.sync.defer.schedule entries=\(entriesByWebViewId.count)")
#endif
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.hasDeferredFullSyncScheduled = false
            self.runDeferredWebViewSync()
        }
    }

    /// Body of the deferred sync. Iterates only entries marked dirty since the
    /// schedule call; skips entirely when nothing's dirty. Re-entrant marks added
    /// during iteration (e.g., transient-recovery retries) re-arm a fresh deferred
    /// via the schedule call, so they're handled on the next tick rather than in
    /// the current sweep. Mirrors TerminalWindowPortal.runDeferredHostedSync.
    private func runDeferredWebViewSync() {
        guard ensureInstalled() else {
            dirtyWebViewIds.removeAll(keepingCapacity: true)
            return
        }
        let snapshot = dirtyWebViewIds
        dirtyWebViewIds.removeAll(keepingCapacity: true)
        guard !snapshot.isEmpty else {
            portalLog("browser.deferredSync.skip", "count=0")
            return
        }
        portalLog("browser.deferredSync.run",
            "count=\(snapshot.count) entryCount=\(entriesByWebViewId.count)"
        )
#if DEBUG
        dlog("browser.portal.sync.defer.tick dirty=\(snapshot.count) entries=\(entriesByWebViewId.count)")
#endif
        pruneDeadEntries()
        for webViewId in snapshot {
            // Skip ids that no longer correspond to a live entry (detached between
            // schedule and run). synchronizeWebView would no-op anyway, but skipping
            // here avoids the lookup churn.
            guard entriesByWebViewId[webViewId] != nil else { continue }
            synchronizeWebView(withId: webViewId, source: "deferredTick")
        }
    }

    private func synchronizeAllWebViews(excluding webViewIdToSkip: ObjectIdentifier?, source: String) {
        guard ensureInstalled() else { return }
        pruneDeadEntries()
        let webViewIds = Array(entriesByWebViewId.keys)
        for webViewId in webViewIds {
            if webViewId == webViewIdToSkip { continue }
            synchronizeWebView(withId: webViewId, source: source)
        }
    }

    private func resetTransientRecoveryRetryIfNeeded(forWebViewId webViewId: ObjectIdentifier, entry: inout Entry) {
        guard entry.transientRecoveryRetriesRemaining != 0 || entry.transientRecoveryReason != nil else { return }
        entry.transientRecoveryReason = nil
        entry.transientRecoveryRetriesRemaining = 0
        entriesByWebViewId[webViewId] = entry
    }

    private func scheduleTransientRecoveryRetryIfNeeded(
        forWebViewId webViewId: ObjectIdentifier,
        entry: inout Entry,
        webView: WKWebView,
        reason: String
    ) -> Bool {
        if entry.transientRecoveryReason != reason {
            entry.transientRecoveryReason = reason
            entry.transientRecoveryRetriesRemaining = Self.transientRecoveryRetryBudget
        }
#if DEBUG
        if entry.transientRecoveryRetriesRemaining <= 0 {
            dlog(
                "browser.portal.sync.deferRecover.skip web=\(browserPortalDebugToken(webView)) " +
                "reason=\(reason) exhausted=1"
            )
        }
#endif
        guard entry.transientRecoveryRetriesRemaining > 0 else { return false }

        entry.transientRecoveryRetriesRemaining -= 1
        entriesByWebViewId[webViewId] = entry
#if DEBUG
        dlog(
            "browser.portal.sync.deferRecover web=\(browserPortalDebugToken(webView)) " +
            "reason=\(reason) remaining=\(entry.transientRecoveryRetriesRemaining)"
        )
#endif
        // Retry only the entry whose recovery is in flight; other entries aren't
        // affected by this transient-recovery cycle. The pass after the last retry
        // is scheduled too: it finds the budget spent and hides the slot, so a page
        // whose anchor never comes back is not left drawn until some later sync.
        dirtyWebViewIds.insert(webViewId)
        scheduleDeferredFullSynchronizeAll()
        return true
    }

    /// Frame size used when a keep-live slot has no real size yet.
    private static let keepLiveFallbackSize = NSSize(width: 1280, height: 800)

    /// Parks a keep-live web view's slot beside the host, never hidden: no
    /// `isHidden`, no `viewDidHide`/`_exitInWindow`, so WebKit keeps the page visible.
    /// The slot sits left of the host bounds, which clip it (no pixels, no hit-testing),
    /// and keeps its last real size so the page layout does not change when the
    /// workspace is hidden.
    private func parkKeepLive(webView: WKWebView, containerView: WindowBrowserSlotView, source: String) {
        _ = synchronizeHostFrameToReference()
        if containerView.superview !== hostView {
            hostView.addSubview(containerView, positioned: .above, relativeTo: nil)
        }
        if webView.superview !== containerView {
            if let sourceSuperview = webView.superview {
                moveWebKitRelatedSubviewsIfNeeded(
                    from: sourceSuperview,
                    to: containerView,
                    primaryWebView: webView,
                    reason: "keepLive.attachContainer"
                )
            } else {
                containerView.addSubview(webView, positioned: .above, relativeTo: nil)
            }
        }
        containerView.pinHostedWebView(webView)

        let current = containerView.frame.size
        let size = current.width > 1 && current.height > 1 ? current : Self.keepLiveFallbackSize
        let hostBounds = hostView.bounds
        let parkedFrame = NSRect(
            x: hostBounds.minX - size.width - 64,
            y: hostBounds.minY,
            width: size.width,
            height: size.height
        )
        if !Self.rectApproximatelyEqual(containerView.frame, parkedFrame) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            containerView.frame = parkedFrame
            containerView.bounds = NSRect(origin: .zero, size: parkedFrame.size)
            webView.frame = containerView.bounds
            CATransaction.commit()
        }

        containerView.setPaneTopChromeHeight(0)
        containerView.setSearchOverlay(nil)
        containerView.setCompanion(nil)
        containerView.setPaneInteraction(nil)
        containerView.setPaneDropContext(nil)
        containerView.setPortalDragDropZone(nil)
        containerView.setDropZoneOverlay(zone: nil)

        if containerView.isHidden {
            containerView.isHidden = false
            webView.browserPortalReattachRenderingState(reason: "keepLive.\(source)")
        }
        ensureChromeOverlayOnTop()
#if DEBUG
        dlog(
            "browser.portal.keepLive.park web=\(browserPortalDebugToken(webView)) " +
            "source=\(source) frame=\(browserPortalDebugFrame(parkedFrame))"
        )
#endif
    }

    /// True while a keep-live web view's slot is parked beside the host (C11-324).
    func isKeepLiveParked(forWebViewId webViewId: ObjectIdentifier) -> Bool {
        guard let entry = entriesByWebViewId[webViewId],
              let webView = entry.webView,
              let containerView = entry.containerView else { return false }
        return webView.isKeepLive && !entry.visibleInUI && !containerView.isHidden
    }

    /// Hosts a web view that has no portal entry yet (its workspace is not mounted, so
    /// SwiftUI never bound it) as an anchor-less keep-live entry in this window. A later
    /// bind from a mounted workspace adopts the entry like any other.
    func hostKeepLive(webView: WKWebView) {
        guard ensureInstalled() else { return }
        let webViewId = ObjectIdentifier(webView)
        guard entriesByWebViewId[webViewId] == nil else { return }
        var entry = Entry(
            webView: webView,
            containerView: nil,
            anchorView: nil,
            visibleInUI: false,
            zPriority: 0,
            dropZone: nil,
            paneDropContext: nil,
            searchOverlay: nil,
            companion: nil,
            paneInteraction: nil,
            workspaceFrameStyle: nil,
            paneTopChromeHeight: 0,
            transientRecoveryReason: nil,
            transientRecoveryRetriesRemaining: 0
        )
        entry.containerView = ensureContainerView(for: entry, webView: webView)
        entriesByWebViewId[webViewId] = entry
        synchronizeWebView(withId: webViewId, source: "keepLive.host")
    }

    /// True for an entry that exists only to keep a web view live (never bound to an anchor).
    func isAnchorless(webViewId: ObjectIdentifier) -> Bool {
        guard let entry = entriesByWebViewId[webViewId] else { return false }
        return entry.anchorView == nil
    }

    /// Applies a keep-live change to an existing entry. Turning it off while hidden
    /// finishes the hide the parked slot skipped, so WebKit sees the view leave the window.
    func setKeepLive(forWebViewId webViewId: ObjectIdentifier, enabled: Bool) {
        guard let entry = entriesByWebViewId[webViewId], let webView = entry.webView else { return }
        let wasParked = isKeepLiveParked(forWebViewId: webViewId)
        webView.isKeepLive = enabled
        if enabled {
            if !entry.visibleInUI { synchronizeWebView(withId: webViewId, source: "keepLive.on") }
        } else if wasParked {
            webView.browserPortalNotifyHidden(reason: "keepLive.off")
            synchronizeWebView(withId: webViewId, source: "keepLive.off")
        }
    }

    private func synchronizeWebView(
        withId webViewId: ObjectIdentifier,
        source: String,
        forcePresentationRefresh: Bool = false
    ) {
        guard ensureInstalled() else { return }
        guard var entry = entriesByWebViewId[webViewId] else { return }
        guard let webView = entry.webView else {
            entriesByWebViewId.removeValue(forKey: webViewId)
            return
        }
        guard let containerView = entry.containerView else {
            entriesByWebViewId.removeValue(forKey: webViewId)
            if let anchor = entry.anchorView {
                webViewByAnchorId.removeValue(forKey: ObjectIdentifier(anchor))
            }
            return
        }
        let previousTransientRecoveryReason = entry.transientRecoveryReason
        func hideContainerView(reason: String) {
            containerView.setPaneTopChromeHeight(0)
            containerView.setSearchOverlay(nil)
            containerView.setCompanion(nil)
            containerView.setPaneDropContext(nil)
            containerView.setPortalDragDropZone(nil)
            containerView.setDropZoneOverlay(zone: nil)
            // Tab/workspace visibility changes should hide the portal slot without forcing
            // WebKit through `_exitInWindow`/`_enterInWindow`, which fires visibilitychange
            // and can trigger page reloads. Reserve the full lifecycle notify for cases
            // where the visible surface is actually leaving the window/render tree.
            if entry.visibleInUI, !containerView.isHidden, webView.superview === containerView {
                webView.browserPortalNotifyHidden(reason: reason)
            }
            containerView.isHidden = true
        }
        func scheduleTransientDetachRecovery(reason: String) -> Bool {
            guard entry.visibleInUI else { return false }
            return scheduleTransientRecoveryRetryIfNeeded(
                forWebViewId: webViewId,
                entry: &entry,
                webView: webView,
                reason: reason
            )
        }
        func preserveVisibleDuringTransientDetach(reason: String) -> Bool {
            guard entry.visibleInUI, !containerView.isHidden else { return false }
            let didScheduleTransientRecovery = scheduleTransientRecoveryRetryIfNeeded(
                forWebViewId: webViewId,
                entry: &entry,
                webView: webView,
                reason: reason
            )
            guard didScheduleTransientRecovery else { return false }
#if DEBUG
            dlog(
                "browser.portal.hidden.deferKeep web=\(browserPortalDebugToken(webView)) " +
                "reason=\(reason) frame=\(browserPortalDebugFrame(containerView.frame))"
            )
#endif
            containerView.setPaneDropContext(nil)
            containerView.setPortalDragDropZone(nil)
            containerView.setDropZoneOverlay(zone: nil)
            return true
        }
        // C11-324: a keep-live web view whose workspace is hidden stays in-window and
        // unhidden, parked outside the host bounds, instead of taking the hide paths below.
        if webView.isKeepLive,
           !entry.visibleInUI,
           window != nil,
           webView.superview === containerView || webView.superview == nil {
            parkKeepLive(webView: webView, containerView: containerView, source: source)
            return
        }
        guard let anchorView = entry.anchorView, let window else {
            if preserveVisibleDuringTransientDetach(reason: "missingAnchorOrWindow") {
                return
            }
            if scheduleTransientDetachRecovery(reason: "missingAnchorOrWindow") {
                hideContainerView(reason: "missingAnchorOrWindow")
                return
            }
            if !entry.visibleInUI {
                resetTransientRecoveryRetryIfNeeded(forWebViewId: webViewId, entry: &entry)
            }
#if DEBUG
            if !containerView.isHidden {
                dlog(
                    "browser.portal.hidden container=\(browserPortalDebugToken(containerView)) " +
                    "web=\(browserPortalDebugToken(webView)) value=1 reason=missingAnchorOrWindow"
                )
            }
#endif
            hideContainerView(reason: "missingAnchorOrWindow")
            return
        }
        guard anchorView.window === window else {
            let isOffWindowReparent =
                entry.visibleInUI &&
                anchorView.window == nil &&
                anchorView.superview != nil
            if isOffWindowReparent {
                if preserveVisibleDuringTransientDetach(reason: "anchorWindowMismatch.offWindow") {
                    return
                }
                if scheduleTransientDetachRecovery(reason: "anchorWindowMismatch") {
                    hideContainerView(reason: "anchorWindowMismatch")
                    return
                }
            }
            if preserveVisibleDuringTransientDetach(reason: "anchorWindowMismatch") {
                return
            }
            if scheduleTransientDetachRecovery(reason: "anchorWindowMismatch") {
                hideContainerView(reason: "anchorWindowMismatch")
                return
            }
#if DEBUG
            if !containerView.isHidden {
                dlog(
                    "browser.portal.hidden container=\(browserPortalDebugToken(containerView)) " +
                    "web=\(browserPortalDebugToken(webView)) value=1 " +
                    "reason=anchorWindowMismatch anchorWindow=\(browserPortalDebugToken(anchorView.window?.contentView))"
                )
            }
#endif
            if !entry.visibleInUI {
                resetTransientRecoveryRetryIfNeeded(forWebViewId: webViewId, entry: &entry)
            }
            hideContainerView(reason: "anchorWindowMismatch")
            return
        }

        var refreshReasons: [String] = []
        if containerView.superview !== hostView {
#if DEBUG
            dlog(
                "browser.portal.reparent container=\(browserPortalDebugToken(containerView)) " +
                "reason=syncAttach super=\(browserPortalDebugToken(containerView.superview))"
            )
#endif
            hostView.addSubview(containerView, positioned: .above, relativeTo: nil)
            refreshReasons.append("syncAttachContainer")
        }
        let shouldPreserveExternalHostForHiddenEntry =
            !entry.visibleInUI &&
            webView.superview !== containerView
        if shouldPreserveExternalHostForHiddenEntry {
#if DEBUG
            dlog(
                "browser.portal.reparent.skip web=\(browserPortalDebugToken(webView)) " +
                "reason=hiddenEntryExternalHost super=\(browserPortalDebugToken(webView.superview)) " +
                "container=\(browserPortalDebugToken(containerView))"
            )
#endif
        } else if webView.superview !== containerView {
#if DEBUG
            dlog(
                "browser.portal.reparent web=\(browserPortalDebugToken(webView)) " +
                "reason=syncAttachContainer super=\(browserPortalDebugToken(webView.superview)) " +
                "container=\(browserPortalDebugToken(containerView))"
            )
#endif
            if let sourceSuperview = webView.superview {
                moveWebKitRelatedSubviewsIfNeeded(
                    from: sourceSuperview,
                    to: containerView,
                    primaryWebView: webView,
                    reason: "sync.attachContainer"
                )
            } else {
                containerView.addSubview(webView, positioned: .above, relativeTo: nil)
            }
            containerView.pinHostedWebView(webView)
            refreshReasons.append("syncAttachWebView")
        } else {
            containerView.pinHostedWebView(webView)
        }

        _ = synchronizeHostFrameToReference()
        let frameInWindow = effectiveAnchorFrameInWindow(for: anchorView)
        let frameInHostRaw = hostView.convert(frameInWindow, from: nil)
        let frameInHost = Self.pixelSnappedRect(frameInHostRaw, in: hostView)
        let hostBounds = hostView.bounds
        let hasFiniteHostBounds =
            hostBounds.origin.x.isFinite &&
            hostBounds.origin.y.isFinite &&
            hostBounds.size.width.isFinite &&
            hostBounds.size.height.isFinite
        let hostBoundsReady = hasFiniteHostBounds && hostBounds.width > 1 && hostBounds.height > 1
        if !hostBoundsReady {
#if DEBUG
            dlog(
                "browser.portal.sync.defer container=\(browserPortalDebugToken(containerView)) " +
                "web=\(browserPortalDebugToken(webView)) " +
                "reason=hostBoundsNotReady host=\(browserPortalDebugFrame(hostBounds)) " +
                "anchor=\(browserPortalDebugFrame(frameInHost)) visibleInUI=\(entry.visibleInUI ? 1 : 0)"
            )
#endif
            if entry.visibleInUI {
                let shouldPreserveVisibleOnTransient = !containerView.isHidden &&
                    scheduleTransientRecoveryRetryIfNeeded(
                        forWebViewId: webViewId,
                        entry: &entry,
                        webView: webView,
                        reason: "hostBoundsNotReady"
                    )
                if shouldPreserveVisibleOnTransient {
#if DEBUG
                    dlog(
                        "browser.portal.hidden.deferKeep web=\(browserPortalDebugToken(webView)) " +
                        "reason=hostBoundsNotReady frame=\(browserPortalDebugFrame(containerView.frame))"
                    )
#endif
                    containerView.setPaneDropContext(nil)
                    containerView.setPortalDragDropZone(nil)
                    containerView.setDropZoneOverlay(zone: nil)
                    return
                }
            } else {
                resetTransientRecoveryRetryIfNeeded(forWebViewId: webViewId, entry: &entry)
            }
            hideContainerView(reason: "hostBoundsNotReady")
            if entry.visibleInUI {
                _ = scheduleTransientRecoveryRetryIfNeeded(
                    forWebViewId: webViewId,
                    entry: &entry,
                    webView: webView,
                    reason: "hostBoundsNotReady"
                )
            } else {
                // Retry only this web view on the next tick once host bounds settle.
                dirtyWebViewIds.insert(webViewId)
                scheduleDeferredFullSynchronizeAll()
            }
            containerView.setPaneTopChromeHeight(0)
            return
        }
        let oldFrame = containerView.frame
        let hasFiniteFrame =
            frameInHost.origin.x.isFinite &&
            frameInHost.origin.y.isFinite &&
            frameInHost.size.width.isFinite &&
            frameInHost.size.height.isFinite
        let clampedFrame = frameInHost.intersection(hostBounds)
        let hasVisibleIntersection =
            !clampedFrame.isNull &&
            clampedFrame.width > 1 &&
            clampedFrame.height > 1
        let targetFrame = hasVisibleIntersection ? clampedFrame : frameInHost
        let anchorHidden = Self.isHiddenOrAncestorHidden(anchorView)
        let tinyFrame = targetFrame.width <= 1 || targetFrame.height <= 1
        let outsideHostBounds = !hasVisibleIntersection
        let shouldHide =
            !entry.visibleInUI ||
            anchorHidden ||
            tinyFrame ||
            !hasFiniteFrame ||
            outsideHostBounds
        let transientRecoveryReason: String? = {
            guard entry.visibleInUI else { return nil }
            if anchorHidden { return "anchorHidden" }
            if !hasFiniteFrame { return "nonFiniteFrame" }
            if outsideHostBounds { return "outsideHostBounds" }
            if tinyFrame { return "tinyFrame" }
            return nil
        }()
        let didScheduleTransientRecovery: Bool = {
            guard let transientRecoveryReason else { return false }
            return scheduleTransientRecoveryRetryIfNeeded(
                forWebViewId: webViewId,
                entry: &entry,
                webView: webView,
                reason: transientRecoveryReason
            )
        }()
        let shouldPreserveVisibleOnTransientGeometry =
            didScheduleTransientRecovery &&
            shouldHide &&
            entry.visibleInUI &&
            !containerView.isHidden
        let recoveredFromTransientGeometry =
            previousTransientRecoveryReason != nil &&
            transientRecoveryReason == nil &&
            !shouldHide
#if DEBUG
        let frameWasClamped = hasFiniteFrame && !Self.rectApproximatelyEqual(frameInHost, targetFrame)
        if frameWasClamped {
            dlog(
                "browser.portal.frame.clamp container=\(browserPortalDebugToken(containerView)) " +
                "web=\(browserPortalDebugToken(webView)) anchor=\(browserPortalDebugToken(anchorView)) " +
                "raw=\(browserPortalDebugFrame(frameInHost)) clamped=\(browserPortalDebugFrame(targetFrame)) " +
                "host=\(browserPortalDebugFrame(hostBounds))"
            )
        }
        let collapsedToTiny = oldFrame.width > 1 && oldFrame.height > 1 && tinyFrame
        let restoredFromTiny = (oldFrame.width <= 1 || oldFrame.height <= 1) && !tinyFrame
        if collapsedToTiny {
            dlog(
                "browser.portal.frame.collapse container=\(browserPortalDebugToken(containerView)) " +
                "web=\(browserPortalDebugToken(webView)) anchor=\(browserPortalDebugToken(anchorView)) " +
                "old=\(browserPortalDebugFrame(oldFrame)) new=\(browserPortalDebugFrame(targetFrame))"
            )
        } else if restoredFromTiny {
            dlog(
                "browser.portal.frame.restore container=\(browserPortalDebugToken(containerView)) " +
                "web=\(browserPortalDebugToken(webView)) anchor=\(browserPortalDebugToken(anchorView)) " +
                "old=\(browserPortalDebugFrame(oldFrame)) new=\(browserPortalDebugFrame(targetFrame))"
            )
        }
#endif
        if shouldPreserveVisibleOnTransientGeometry {
            let hasExistingVisibleFrame =
                oldFrame.width > 1 &&
                oldFrame.height > 1 &&
                containerView.bounds.width > 1 &&
                containerView.bounds.height > 1
#if DEBUG
            dlog(
                "browser.portal.hidden.deferKeep web=\(browserPortalDebugToken(webView)) " +
                "reason=\(transientRecoveryReason ?? "unknown") frame=\(browserPortalDebugFrame(containerView.frame)) " +
                "keepFrame=\(hasExistingVisibleFrame ? 1 : 0)"
            )
#endif
            if hasExistingVisibleFrame {
                containerView.setDropZoneOverlay(zone: nil)
                containerView.setPaneDropContext(nil)
                containerView.setPortalDragDropZone(nil)
                return
            }
        }
        if !Self.rectApproximatelyEqual(oldFrame, targetFrame) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            containerView.frame = targetFrame
            CATransaction.commit()
            refreshReasons.append("frame")
        }

        let expectedContainerBounds = NSRect(origin: .zero, size: targetFrame.size)
        if !Self.rectApproximatelyEqual(containerView.bounds, expectedContainerBounds) {
            let oldContainerBounds = containerView.bounds
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            containerView.bounds = expectedContainerBounds
            CATransaction.commit()
#if DEBUG
            dlog(
                "browser.portal.bounds.normalize container=\(browserPortalDebugToken(containerView)) " +
                "web=\(browserPortalDebugToken(webView)) old=\(browserPortalDebugFrame(oldContainerBounds)) " +
                "target=\(browserPortalDebugFrame(expectedContainerBounds))"
            )
#endif
            refreshReasons.append("bounds")
        }

        let containerOwnsWebView = webView.superview === containerView
        let containerBounds = containerView.bounds
        let preNormalizeWebFrame = containerOwnsWebView ? webView.frame : .zero
        let inspectorHeightFromInsets = max(0, containerBounds.height - preNormalizeWebFrame.height)
        let inspectorHeightFromOverflow = max(0, preNormalizeWebFrame.maxY - containerBounds.maxY)
        let inspectorHeightApprox = max(inspectorHeightFromInsets, inspectorHeightFromOverflow)
#if DEBUG
        let inspectorSubviews = Self.inspectorSubviewCount(in: containerView)
#endif
        if containerOwnsWebView,
           let repairedBottomDockFrame = Self.repairedBottomDockedPageFrame(
               in: containerView,
               primaryWebView: webView
           ) {
            let oldWebFrame = preNormalizeWebFrame
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            webView.frame = repairedBottomDockFrame
            CATransaction.commit()
#if DEBUG
            dlog(
                "browser.portal.webframe.bottomDockRepair web=\(browserPortalDebugToken(webView)) " +
                "container=\(browserPortalDebugToken(containerView)) old=\(browserPortalDebugFrame(oldWebFrame)) " +
                "new=\(browserPortalDebugFrame(repairedBottomDockFrame)) bounds=\(browserPortalDebugFrame(containerBounds)) " +
                "inspectorHApprox=\(String(format: "%.1f", inspectorHeightApprox)) " +
                "inspectorInsets=\(String(format: "%.1f", inspectorHeightFromInsets)) " +
                "inspectorOverflow=\(String(format: "%.1f", inspectorHeightFromOverflow)) " +
                "inspectorSubviews=\(inspectorSubviews) " +
                "source=\(source)"
            )
#endif
            refreshReasons.append("webFrameBottomDock")
        } else if containerOwnsWebView && Self.frameExtendsOutsideBounds(preNormalizeWebFrame, bounds: containerBounds) {
            let oldWebFrame = preNormalizeWebFrame
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            webView.frame = containerBounds
            CATransaction.commit()
#if DEBUG
            dlog(
                "browser.portal.webframe.normalize web=\(browserPortalDebugToken(webView)) " +
                "container=\(browserPortalDebugToken(containerView)) old=\(browserPortalDebugFrame(oldWebFrame)) " +
                "new=\(browserPortalDebugFrame(webView.frame)) bounds=\(browserPortalDebugFrame(containerBounds)) " +
                "inspectorHApprox=\(String(format: "%.1f", inspectorHeightApprox)) " +
                "inspectorInsets=\(String(format: "%.1f", inspectorHeightFromInsets)) " +
                "inspectorOverflow=\(String(format: "%.1f", inspectorHeightFromOverflow)) " +
                "inspectorSubviews=\(inspectorSubviews) " +
                "source=\(source)"
            )
#endif
            refreshReasons.append("webFrame")
        }

        let revealedForDisplay = !shouldHide && containerView.isHidden
        if shouldHide, !containerView.isHidden, !shouldPreserveVisibleOnTransientGeometry {
#if DEBUG
            dlog(
                "browser.portal.hidden container=\(browserPortalDebugToken(containerView)) " +
                "web=\(browserPortalDebugToken(webView)) value=\(shouldHide ? 1 : 0) " +
                "visibleInUI=\(entry.visibleInUI ? 1 : 0) anchorHidden=\(anchorHidden ? 1 : 0) " +
                "tiny=\(tinyFrame ? 1 : 0) finite=\(hasFiniteFrame ? 1 : 0) " +
                    "outside=\(outsideHostBounds ? 1 : 0) frame=\(browserPortalDebugFrame(targetFrame)) " +
                    "host=\(browserPortalDebugFrame(hostBounds))"
            )
#endif
            hideContainerView(reason: transientRecoveryReason ?? "geometryHidden")
        } else if !shouldHide, containerView.isHidden {
#if DEBUG
            dlog(
                "browser.portal.hidden container=\(browserPortalDebugToken(containerView)) " +
                "web=\(browserPortalDebugToken(webView)) value=0 " +
                "visibleInUI=\(entry.visibleInUI ? 1 : 0) anchorHidden=\(anchorHidden ? 1 : 0) " +
                "tiny=\(tinyFrame ? 1 : 0) finite=\(hasFiniteFrame ? 1 : 0) " +
                "outside=\(outsideHostBounds ? 1 : 0) frame=\(browserPortalDebugFrame(targetFrame)) " +
                "host=\(browserPortalDebugFrame(hostBounds))"
            )
#endif
            containerView.isHidden = false
        }
        containerView.setPaneTopChromeHeight(shouldHide ? 0 : entry.paneTopChromeHeight)
        containerView.setSearchOverlay(shouldHide ? nil : entry.searchOverlay)
        containerView.setCompanion(shouldHide ? nil : entry.companion)
        // Re-raise the pane-interaction overlay above the WKWebView the portal just
        // re-added during this sync pass. The overlay host observes the runtime
        // itself — we only need to ensure it stays on top of the z-order.
        containerView.setPaneInteraction(shouldHide ? nil : entry.paneInteraction)
        containerView.setPaneDropContext(containerView.isHidden ? nil : entry.paneDropContext)
        containerView.setDropZoneOverlay(zone: containerView.isHidden ? nil : entry.dropZone)
        if revealedForDisplay {
            refreshReasons.append("reveal")
        }
        if recoveredFromTransientGeometry {
            // Drag/reparent churn can recover to the same visible frame we preserved.
            // Force a redraw so WebKit doesn't keep stale tiles until a later resize/focus.
            refreshReasons.append("transientRecovery")
        }
        if forcePresentationRefresh {
            refreshReasons.append("anchor")
        }
        if transientRecoveryReason == nil {
            resetTransientRecoveryRetryIfNeeded(forWebViewId: webViewId, entry: &entry)
        }
        let hostedInspectorAdjustedDuringSync =
            containerOwnsWebView &&
            hostView.reapplyHostedInspectorDividerIfNeeded(in: containerView, reason: "portal.sync")
        let presentationUpdateKind = HostedWebViewPresentationUpdateKind.resolve(
            reasons: refreshReasons
        )
        if !shouldHide, containerOwnsWebView, presentationUpdateKind != .none {
            if presentationUpdateKind == .refresh &&
                hostedInspectorAdjustedDuringSync &&
                !recoveredFromTransientGeometry {
#if DEBUG
                dlog(
                    "browser.portal.refresh.skip web=\(browserPortalDebugToken(webView)) " +
                    "container=\(browserPortalDebugToken(containerView)) reason=\(source):" +
                    "\(refreshReasons.joined(separator: ",")) adjustedDuringSync=1"
                )
#endif
            } else {
                let refreshReason = "\(source):" + refreshReasons.joined(separator: ",")
                switch presentationUpdateKind {
                case .none:
                    break
                case .geometryOnly:
                    invalidateHostedWebViewGeometry(
                        webView,
                        in: containerView,
                        reason: refreshReason
                    )
                case .refresh:
                    refreshHostedWebViewPresentation(
                        webView,
                        in: containerView,
                        reason: refreshReason
                    )
                }
            }
        }
        if containerOwnsWebView, !hostedInspectorAdjustedDuringSync {
            // Keep the existing post-sync pass for cases where the inspector candidate
            // appears only after WebKit settles, but avoid a second apply when sync already clamped it.
            _ = hostView.reapplyHostedInspectorDividerIfNeeded(in: containerView, reason: "portal.sync.postRefresh")
        }
        ensureChromeOverlayOnTop()
        portalLog("browser.sync.result",
            "webViewId=\(portalLogToken(webViewId)) " +
            "source=\(source) " +
            "oldFrame=\(portalLogFrame(oldFrame)) " +
            "targetFrame=\(portalLogFrame(targetFrame)) " +
            "shouldHide=\(shouldHide ? 1 : 0) " +
            "containerHidden=\(containerView.isHidden ? 1 : 0) " +
            "entryCount=\(entriesByWebViewId.count)"
        )
#if DEBUG
        dlog(
            "browser.portal.sync.result web=\(browserPortalDebugToken(webView)) source=\(source) " +
            "container=\(browserPortalDebugToken(containerView)) " +
            "anchor=\(browserPortalDebugToken(anchorView)) host=\(browserPortalDebugToken(hostView)) " +
            "hostWin=\(hostView.window?.windowNumber ?? -1) " +
            "old=\(browserPortalDebugFrame(oldFrame)) raw=\(browserPortalDebugFrame(frameInHost)) " +
            "target=\(browserPortalDebugFrame(targetFrame)) hide=\(shouldHide ? 1 : 0) " +
            "entryVisible=\(entry.visibleInUI ? 1 : 0) " +
            "containerOwnsWeb=\(containerOwnsWebView ? 1 : 0) " +
            "inspectorAdjusted=\(hostedInspectorAdjustedDuringSync ? 1 : 0) " +
            "containerHidden=\(containerView.isHidden ? 1 : 0) webHidden=\(webView.isHidden ? 1 : 0) " +
            "containerBounds=\(browserPortalDebugFrame(containerView.bounds)) " +
            "preWebFrame=\(browserPortalDebugFrame(preNormalizeWebFrame)) " +
            "webFrame=\(browserPortalDebugFrame(webView.frame)) webBounds=\(browserPortalDebugFrame(webView.bounds)) " +
            "inspectorHApprox=\(String(format: "%.1f", inspectorHeightApprox)) " +
            "inspectorInsets=\(String(format: "%.1f", inspectorHeightFromInsets)) " +
            "inspectorOverflow=\(String(format: "%.1f", inspectorHeightFromOverflow)) " +
            "inspectorSubviews=\(inspectorSubviews)"
        )
#endif
    }

    private func pruneDeadEntries() {
        let currentWindow = window
        let deadWebViewIds = entriesByWebViewId.compactMap { webViewId, entry -> ObjectIdentifier? in
            guard entry.webView != nil else { return webViewId }
            guard let container = entry.containerView else { return webViewId }
            guard let anchor = entry.anchorView else {
                // Workspace switching hides retiring browser portals before SwiftUI unmounts
                // their anchor views. Keep the hidden WKWebView/slot alive so switching back
                // can rebind the existing view instead of forcing a full WebKit reload.
                return nil
            }
            if container.superview == nil || !container.isDescendant(of: hostView) {
                return webViewId
            }
            let anchorInvalidForCurrentHost =
                anchor.window !== currentWindow ||
                anchor.superview == nil ||
                (installedReferenceView.map { !anchor.isDescendant(of: $0) } ?? false)
            if anchorInvalidForCurrentHost {
                // Hidden browser portals can legitimately be off-tree between workspace
                // deactivation and the next rebind. Preserve them until an explicit detach
                // (panel close, window teardown, or web view replacement) says otherwise.
                return nil
            }
            return nil
        }

        for webViewId in deadWebViewIds {
            detachWebView(withId: webViewId)
        }

        let validAnchorIds = Set(entriesByWebViewId.compactMap { _, entry in
            entry.anchorView.map { ObjectIdentifier($0) }
        })
        webViewByAnchorId = webViewByAnchorId.filter { validAnchorIds.contains($0.key) }
    }

    func webViewIds() -> Set<ObjectIdentifier> {
        Set(entriesByWebViewId.keys)
    }

    func tearDown() {
        removeGeometryObservers()
        for webViewId in Array(entriesByWebViewId.keys) {
            detachWebView(withId: webViewId)
        }
        hostView.removeFromSuperview()
        installedContainerView = nil
        installedReferenceView = nil
    }

#if DEBUG
    func debugEntryCount() -> Int {
        entriesByWebViewId.count
    }

    func debugHostedSubviewCount() -> Int {
        hostView.subviews.count
    }
#endif

    func debugSnapshot(forWebViewId webViewId: ObjectIdentifier) -> BrowserWindowPortalRegistry.DebugSnapshot? {
        guard let entry = entriesByWebViewId[webViewId] else { return nil }
        let frameInWindow: CGRect = {
            guard let container = entry.containerView, container.window != nil else { return .zero }
            return container.convert(container.bounds, to: nil)
        }()
        return BrowserWindowPortalRegistry.DebugSnapshot(
            visibleInUI: entry.visibleInUI,
            containerHidden: entry.containerView?.isHidden ?? true,
            keepLiveParked: isKeepLiveParked(forWebViewId: webViewId),
            frameInWindow: frameInWindow
        )
    }

    func webViewAtWindowPoint(_ windowPoint: NSPoint) -> WKWebView? {
        browserHitAtWindowPoint(windowPoint)?.webView
    }

    func isVeiled(webViewId: ObjectIdentifier) -> Bool {
        entriesByWebViewId[webViewId]?.containerView?.companionVeilBlocksPage == true
    }

    /// The browser under a window point, and whether a companion veil covers it.
    func browserHitAtWindowPoint(_ windowPoint: NSPoint) -> (webView: WKWebView, veiled: Bool)? {
        guard ensureInstalled() else { return nil }
        let point = hostView.convert(windowPoint, from: nil)
        for subview in hostView.subviews.reversed() {
            guard let container = subview as? WindowBrowserSlotView else { continue }
            guard !container.isHidden else { continue }
            guard container.frame.contains(point) else { continue }
            guard let webView = entriesByWebViewId
                .first(where: { _, entry in entry.containerView === container })?
                .value
                .webView else { continue }
            return (webView, container.companionVeilBlocksPage)
        }
        return nil
    }
}

@MainActor
enum BrowserWindowPortalRegistry {
    struct DebugSnapshot {
        let visibleInUI: Bool
        let containerHidden: Bool
        /// A keep-live slot parked beside the host: unhidden on purpose (C11-324).
        let keepLiveParked: Bool
        let frameInWindow: CGRect
    }

    private static var portalsByWindowId: [ObjectIdentifier: WindowBrowserPortal] = [:]
    private static var webViewToWindowId: [ObjectIdentifier: ObjectIdentifier] = [:]

    private static func postRegistryDidChange(for webView: WKWebView) {
        NotificationCenter.default.post(name: .browserPortalRegistryDidChange, object: webView)
    }

    private static func installWindowCloseObserverIfNeeded(for window: NSWindow) {
        guard objc_getAssociatedObject(window, &cmuxWindowBrowserPortalCloseObserverKey) == nil else { return }
        let windowId = ObjectIdentifier(window)
        let observer = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak window] _ in
            MainActor.assumeIsolated {
                if let window {
                    removePortal(for: window)
                } else {
                    removePortal(windowId: windowId, window: nil)
                }
            }
        }
        objc_setAssociatedObject(
            window,
            &cmuxWindowBrowserPortalCloseObserverKey,
            observer,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
    }

    private static func removePortal(for window: NSWindow) {
        removePortal(windowId: ObjectIdentifier(window), window: window)
    }

    private static func removePortal(windowId: ObjectIdentifier, window: NSWindow?) {
        if let portal = portalsByWindowId.removeValue(forKey: windowId) {
            portal.tearDown()
        }
        webViewToWindowId = webViewToWindowId.filter { $0.value != windowId }

        guard let window else { return }
        if let observer = objc_getAssociatedObject(window, &cmuxWindowBrowserPortalCloseObserverKey) {
            NotificationCenter.default.removeObserver(observer)
        }
        objc_setAssociatedObject(window, &cmuxWindowBrowserPortalCloseObserverKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        objc_setAssociatedObject(window, &cmuxWindowBrowserPortalKey, nil, .OBJC_ASSOCIATION_RETAIN)
    }

    private static func pruneWebViewMappings(for windowId: ObjectIdentifier, validWebViewIds: Set<ObjectIdentifier>) {
        webViewToWindowId = webViewToWindowId.filter { webViewId, mappedWindowId in
            mappedWindowId != windowId || validWebViewIds.contains(webViewId)
        }
    }

    private static func portal(for window: NSWindow) -> WindowBrowserPortal {
        if let existing = objc_getAssociatedObject(window, &cmuxWindowBrowserPortalKey) as? WindowBrowserPortal {
            portalsByWindowId[ObjectIdentifier(window)] = existing
            installWindowCloseObserverIfNeeded(for: window)
            return existing
        }

        let portal = WindowBrowserPortal(window: window)
        objc_setAssociatedObject(window, &cmuxWindowBrowserPortalKey, portal, .OBJC_ASSOCIATION_RETAIN)
        portalsByWindowId[ObjectIdentifier(window)] = portal
        installWindowCloseObserverIfNeeded(for: window)
        return portal
    }

    static func invalidateChromeOverlay(for window: NSWindow) {
        existingPortal(for: window)?.invalidateChromeOverlay()
    }

    static func invalidateAreaFrames(for window: NSWindow) {
        existingPortal(for: window)?.invalidateAreaFrames()
    }

    static func windowsWithPortals() -> [NSWindow] {
        portalsByWindowId.values.compactMap { $0.window }
    }

    private static func existingPortal(for window: NSWindow) -> WindowBrowserPortal? {
        if let existing = objc_getAssociatedObject(window, &cmuxWindowBrowserPortalKey) as? WindowBrowserPortal {
            return existing
        }
        return portalsByWindowId[ObjectIdentifier(window)]
    }

#if DEBUG
    static func portalForTesting(window: NSWindow) -> WindowBrowserPortal? {
        existingPortal(for: window)
    }

    static func ensurePortalForTesting(window: NSWindow) -> WindowBrowserPortal {
        portal(for: window)
    }
#endif

    static func bind(webView: WKWebView, to anchorView: NSView, visibleInUI: Bool, zPriority: Int = 0) {
        guard let window = anchorView.window else { return }

        let windowId = ObjectIdentifier(window)
        let webViewId = ObjectIdentifier(webView)
        let nextPortal = portal(for: window)

        if let oldWindowId = webViewToWindowId[webViewId],
           oldWindowId != windowId {
            portalsByWindowId[oldWindowId]?.detachWebView(withId: webViewId)
        }

        nextPortal.bind(webView: webView, to: anchorView, visibleInUI: visibleInUI, zPriority: zPriority)
        webViewToWindowId[webViewId] = windowId
        pruneWebViewMappings(for: windowId, validWebViewIds: nextPortal.webViewIds())
        postRegistryDidChange(for: webView)
    }

    static func synchronizeForAnchor(_ anchorView: NSView) {
        guard let window = anchorView.window else { return }
        let portal = portal(for: window)
        portal.synchronizeWebViewForAnchor(anchorView)
    }

    /// Update visibleInUI/zPriority on an existing portal entry without rebinding.
    /// Called when a bind is deferred because the new host is temporarily off-window.
    static func updateEntryVisibility(for webView: WKWebView, visibleInUI: Bool, zPriority: Int) {
        let webViewId = ObjectIdentifier(webView)
        guard let windowId = webViewToWindowId[webViewId],
              let portal = portalsByWindowId[windowId] else { return }
        portal.updateEntryVisibility(forWebViewId: webViewId, visibleInUI: visibleInUI, zPriority: zPriority)
        postRegistryDidChange(for: webView)
    }

    static func isWebView(_ webView: WKWebView, boundTo anchorView: NSView) -> Bool {
        let webViewId = ObjectIdentifier(webView)
        guard let window = anchorView.window else { return false }
        let windowId = ObjectIdentifier(window)
        guard webViewToWindowId[webViewId] == windowId,
              let portal = portalsByWindowId[windowId] else { return false }
        return portal.isWebViewBoundToAnchor(withId: webViewId, anchorView: anchorView)
    }

    static func hide(webView: WKWebView, source: String = "externalHide") {
        let webViewId = ObjectIdentifier(webView)
        guard let windowId = webViewToWindowId[webViewId],
              let portal = portalsByWindowId[windowId] else { return }
        portal.hideWebView(withId: webViewId, source: source)
        postRegistryDidChange(for: webView)
    }

    /// Turns keep-live on or off for a web view (C11-324). Safe before the web view has a
    /// portal entry: the flag is read when the entry first syncs while hidden.
    ///
    /// With no portal mapping yet and `hostWindow` given (the window that owns the panel's
    /// workspace), enabling creates an anchor-less host there so the page is live without the
    /// operator visiting the workspace. Disabling releases such a host entirely.
    static func setKeepLive(for webView: WKWebView, enabled: Bool, hostWindow: NSWindow? = nil) {
        let webViewId = ObjectIdentifier(webView)
        guard let windowId = webViewToWindowId[webViewId],
              let portal = portalsByWindowId[windowId] else {
            webView.isKeepLive = enabled
            guard enabled, let hostWindow else { return }
            let hostId = ObjectIdentifier(hostWindow)
            let hostPortal = portal(for: hostWindow)
            webViewToWindowId[webViewId] = hostId
            hostPortal.hostKeepLive(webView: webView)
            postRegistryDidChange(for: webView)
            return
        }
        portal.setKeepLive(forWebViewId: webViewId, enabled: enabled)
        if !enabled, portal.isAnchorless(webViewId: webViewId) {
            detach(webView: webView)
            return
        }
        postRegistryDidChange(for: webView)
    }

#if DEBUG
    static func debugEntryCount() -> Int {
        portalsByWindowId.values.reduce(0) { $0 + $1.debugEntryCount() }
    }
#endif

    static func updateDropZoneOverlay(for webView: WKWebView, zone: DropZone?) {
        let webViewId = ObjectIdentifier(webView)
        guard let windowId = webViewToWindowId[webViewId],
              let portal = portalsByWindowId[windowId] else { return }
        portal.updateDropZoneOverlay(forWebViewId: webViewId, zone: zone)
    }

    static func updatePaneDropContext(for webView: WKWebView, context: BrowserAreaDropContext?) {
        let webViewId = ObjectIdentifier(webView)
        guard let windowId = webViewToWindowId[webViewId],
              let portal = portalsByWindowId[windowId] else { return }
        portal.updatePaneDropContext(forWebViewId: webViewId, context: context)
    }

    static func updateSearchOverlay(
        for webView: WKWebView,
        configuration: BrowserPortalSearchOverlayConfiguration?
    ) {
        let webViewId = ObjectIdentifier(webView)
        guard let windowId = webViewToWindowId[webViewId],
              let portal = portalsByWindowId[windowId] else { return }
        portal.updateSearchOverlay(forWebViewId: webViewId, configuration: configuration)
    }

    static func updateCompanion(
        for webView: WKWebView,
        configuration: BrowserPortalCompanionConfiguration?
    ) {
        let webViewId = ObjectIdentifier(webView)
        guard let windowId = webViewToWindowId[webViewId],
              let portal = portalsByWindowId[windowId] else { return }
        portal.updateCompanion(forWebViewId: webViewId, configuration: configuration)
    }

    static func updatePaneInteraction(
        for webView: WKWebView,
        configuration: BrowserPortalAreaInteractionConfiguration?
    ) {
        let webViewId = ObjectIdentifier(webView)
        guard let windowId = webViewToWindowId[webViewId],
              let portal = portalsByWindowId[windowId] else { return }
        portal.updatePaneInteraction(forWebViewId: webViewId, configuration: configuration)
    }

    static func updateWorkspaceFrameStyle(for webView: WKWebView, style: PortalWorkspaceFrameStyle?) {
        let webViewId = ObjectIdentifier(webView)
        guard let windowId = webViewToWindowId[webViewId],
              let portal = portalsByWindowId[windowId] else { return }
        portal.updateWorkspaceFrameStyle(forWebViewId: webViewId, style: style)
    }

    static func searchOverlayPanelId(for responder: NSResponder, in window: NSWindow) -> UUID? {
        let windowId = ObjectIdentifier(window)
        guard let portal = portalsByWindowId[windowId] else { return nil }
        return portal.searchOverlayPanelId(for: responder)
    }

    @discardableResult
    static func yieldSearchOverlayFocusIfOwned(by panelId: UUID, in window: NSWindow) -> Bool {
        let windowId = ObjectIdentifier(window)
        guard let portal = portalsByWindowId[windowId] else { return false }
        return portal.yieldSearchOverlayFocusIfOwned(by: panelId)
    }

    static func updatePaneTopChromeHeight(for webView: WKWebView, height: CGFloat) {
        let webViewId = ObjectIdentifier(webView)
        guard let windowId = webViewToWindowId[webViewId],
              let portal = portalsByWindowId[windowId] else { return }
        portal.updatePaneTopChromeHeight(forWebViewId: webViewId, height: height)
    }

    static func detach(webView: WKWebView) {
        let webViewId = ObjectIdentifier(webView)
        guard let windowId = webViewToWindowId.removeValue(forKey: webViewId) else { return }
        portalsByWindowId[windowId]?.detachWebView(withId: webViewId)
        postRegistryDidChange(for: webView)
    }

    static func webViewAtWindowPoint(_ windowPoint: NSPoint, in window: NSWindow) -> WKWebView? {
        let windowId = ObjectIdentifier(window)
        guard let portal = portalsByWindowId[windowId] else { return nil }
        return portal.webViewAtWindowPoint(windowPoint)
    }

    static func browserHitAtWindowPoint(_ windowPoint: NSPoint, in window: NSWindow) -> (webView: WKWebView, veiled: Bool)? {
        portalsByWindowId[ObjectIdentifier(window)]?.browserHitAtWindowPoint(windowPoint)
    }

    /// A companion veil covers this web view's page.
    static func isVeiled(webView: WKWebView) -> Bool {
        let webViewId = ObjectIdentifier(webView)
        guard let windowId = webViewToWindowId[webViewId],
              let portal = portalsByWindowId[windowId] else { return false }
        return portal.isVeiled(webViewId: webViewId)
    }

    static func refresh(webView: WKWebView, reason: String) {
        let webViewId = ObjectIdentifier(webView)
        guard let windowId = webViewToWindowId[webViewId],
              let portal = portalsByWindowId[windowId] else { return }
        portal.forceRefreshWebView(withId: webViewId, reason: reason)
        postRegistryDidChange(for: webView)
    }

    static func debugSnapshot(for webView: WKWebView) -> DebugSnapshot? {
        let webViewId = ObjectIdentifier(webView)
        guard let windowId = webViewToWindowId[webViewId],
              let portal = portalsByWindowId[windowId] else { return nil }
        return portal.debugSnapshot(forWebViewId: webViewId)
    }

#if DEBUG
    static func debugPortalCount() -> Int {
        portalsByWindowId.count
    }
#endif
}

// C11-530: diagnostics deliberately bypass ensureInstalled and orphan cleanup.
extension WindowBrowserPortal {
    func diagnosticSnapshot(_ geometry: PortalSnapshotGeometry, identities: [ObjectIdentifier: [String: UUID]]) -> [String: Any] {
        let entriesComplete = entriesByWebViewId.count <= PortalSnapshotGeometry.entryLimit
        let dividers = chromeOverlayView.diagnosticDividers(geometry)
        var frames: [NSRect] = []
        var registeredContainers: Set<ObjectIdentifier> = []
        let entries = entriesByWebViewId.prefix(PortalSnapshotGeometry.entryLimit).map { key, entry -> [String: Any] in
            if let container = entry.containerView { registeredContainers.insert(ObjectIdentifier(container)) }
            if entry.visibleInUI, let container = entry.containerView, !container.isHidden, container.superview === hostView { frames.append(container.frame) }
            var row = PortalSnapshotGeometry.entry(source: key, content: entry.webView, hosted: entry.containerView,
                anchor: entry.anchorView, host: hostView, overlay: chromeOverlayView, window: window, visible: entry.visibleInUI,
                priority: entry.zPriority, style: entry.workspaceFrameStyle, dividers: dividers,
                identity: identities[key], geometryComplete: !geometry.truncated)
            row["keep_live_parked"] = isKeepLiveParked(forWebViewId: key)
            row["pane_top_chrome_height"] = PortalSnapshotGeometry.number(entry.paneTopChromeHeight)
            row["recovery_retries_remaining"] = entry.transientRecoveryRetriesRemaining
            row["recovery_reason"] = entry.transientRecoveryReason as Any? ?? NSNull()
            return row
        }
        let children = hostView.subviews
        let unmatched = children.prefix(PortalSnapshotGeometry.entryLimit).compactMap { child -> Any? in
            guard entriesComplete, child is WindowBrowserSlotView, !registeredContainers.contains(ObjectIdentifier(child)) else { return nil }
            return PortalSnapshotGeometry.view(child)
        }
        return ["present": true, "host": PortalSnapshotGeometry.view(hostView), "entries": entries,
                "entry_count": entriesByWebViewId.count, "entries_truncated": !entriesComplete,
                "anchor_mapping_count": webViewByAnchorId.count,
                "unmatched_hosted_views": unmatched, "unmatched_classification_complete": entriesComplete,
                "host_subviews_truncated": children.count > PortalSnapshotGeometry.entryLimit,
                "overlay": chromeOverlayView.diagnosticSnapshot(geometry, hostedFrames: frames, entriesComplete: entriesComplete)]
    }
}

extension BrowserWindowPortalRegistry {
    static func diagnosticSnapshot(window: NSWindow, geometry: PortalSnapshotGeometry, identities: [ObjectIdentifier: [String: UUID]]) -> [String: Any] {
        portalsByWindowId[ObjectIdentifier(window)]?.diagnosticSnapshot(geometry, identities: identities) ?? ["present": false]
    }
}

// C11H-330: browser panels show the evaporation bar over the page, in the
// portal slot (a SwiftUI overlay would sit under the portal-hosted web view).
extension WindowBrowserSlotView: FlagEvaporationBarHost {
    /// The slot hosting `webView`; DevTools may wrap it, so walk up.
    static func enclosing(_ webView: WKWebView) -> WindowBrowserSlotView? {
        var current = webView.superview
        while let view = current {
            if let slot = view as? WindowBrowserSlotView { return slot }
            current = view.superview
        }
        return nil
    }

    func startEvaporationBar(color: NSColor, duration: TimeInterval, elapsed: TimeInterval) {
        evaporationBarMount.start(in: self, above: nil, color: color, duration: duration, elapsed: elapsed)
        sortInteractionLayers()
    }

    func cancelEvaporationBar() { evaporationBarMount.cancel() }
    func prepareEvaporationFade() {}
    func evaporationLowered() { evaporationBarMount.fadeOut() }
}
