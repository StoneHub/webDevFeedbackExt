#if DEBUG
import AppKit
import SwiftUI

/// Public read-only snapshot of a registered target in top-left window content coordinates.
/// Available in DEBUG builds only (wrap callers in `#if DEBUG`). Allows host layout-audit harnesses
/// to reuse the single DevFeedback probe without mounting duplicate NSView probes on every tagged view.
/// Note: `visibleBounds` and `clipRatio` reflect AppKit `NSClipView` and `visibleRect` clipping;
/// pure SwiftUI `.clipped()` or `.feedbackViewport()` anchors are not included in this AppKit snapshot.
public struct FeedbackTargetSnapshot: Equatable, Sendable {
    public let id: String
    public let label: String
    public let file: String
    public let line: UInt
    public let sourceBounds: CGRect
    public let visibleBounds: CGRect
    public let clipRatio: Double
}

@MainActor
public enum FeedbackWindowInspector {
    public static func targets(in window: NSWindow) -> [FeedbackTargetSnapshot] {
        FeedbackWindowRegistry.shared.snapshots(in: window)
    }
}

/// Weak registrations do not retain windows, hosted roots, or removed targets.
@MainActor
final class FeedbackWindowRegistry: ObservableObject {
    static let shared = FeedbackWindowRegistry()
    private let probes = NSHashTable<FeedbackTargetProbe>.weakObjects()
    private let overlays = NSHashTable<FeedbackOverlayProbe>.weakObjects()
    private var observers: [NSObjectProtocol] = []

    init() {
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.objectWillChange.send() }
            })
        }
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    func register(_ probe: FeedbackTargetProbe) { probes.add(probe) }
    func register(_ overlay: FeedbackOverlayProbe) {
        overlays.add(overlay)
        Task { @MainActor [weak self] in self?.objectWillChange.send() }
    }
    func session(for window: NSWindow?) -> FeedbackSession? {
        guard let window else { return nil }
        return overlays.allObjects.first { $0.window === window || $0.session?.owns(window) == true }?.session
    }
    func targets(in overlay: NSView) -> [VisibleFeedbackTarget] {
        guard let window = overlay.window else { return [] }
        return probes.allObjects.compactMap { probe in
            guard probe.window === window, !probe.isHiddenOrHasHiddenAncestor else { return nil }
            let source = probe.convert(probe.bounds, to: overlay)
            // visibleRect includes AppKit ancestor clipping, notably NSClipView scrolling.
            var clips = [probe.convert(probe.visibleRect, to: overlay), overlay.bounds]
            var ancestor = probe.superview
            while let view = ancestor {
                if view is NSClipView { clips.append(view.convert(view.bounds, to: overlay)) }
                ancestor = view.superview
            }
            return VisibleFeedbackTarget(id: probe.registrationID, target: probe.target, bounds: source, viewports: clips)
        }
    }

    func snapshots(in window: NSWindow) -> [FeedbackTargetSnapshot] {
        guard let contentView = window.contentView else { return [] }
        contentView.layoutSubtreeIfNeeded()
        let contentBounds = contentView.bounds
        let contentHeight = contentBounds.height

        func toTopLeft(_ rect: CGRect) -> CGRect {
            if contentView.isFlipped { return rect }
            return CGRect(
                x: rect.minX,
                y: contentHeight - rect.maxY,
                width: rect.width,
                height: rect.height
            )
        }

        var result: [FeedbackTargetSnapshot] = []
        for probe in probes.allObjects {
            guard probe.window === window,
                  !probe.isHiddenOrHasHiddenAncestor,
                  probe.bounds.width > 0.5,
                  probe.bounds.height > 0.5
            else { continue }
            let rawSource = probe.convert(probe.bounds, to: contentView)
            var visible = probe.convert(probe.visibleRect, to: contentView).intersection(contentBounds)
            var ancestor = probe.superview
            while let view = ancestor {
                if view is NSClipView {
                    visible = visible.intersection(view.convert(view.bounds, to: contentView))
                }
                ancestor = view.superview
            }
            let sourceTopLeft = toTopLeft(rawSource)
            let visibleTopLeft = visible.isNull ? CGRect.zero : toTopLeft(visible)
            let sourceArea = max(sourceTopLeft.width * sourceTopLeft.height, 1)
            let visibleArea = max(visibleTopLeft.width * visibleTopLeft.height, 0)
            let clipRatio = Double(((1.0 - min(visibleArea / sourceArea, 1.0)) * 1000).rounded() / 1000)
            result.append(
                FeedbackTargetSnapshot(
                    id: probe.target.id,
                    label: probe.target.label,
                    file: probe.target.file,
                    line: probe.target.line,
                    sourceBounds: sourceTopLeft,
                    visibleBounds: visibleTopLeft,
                    clipRatio: clipRatio
                )
            )
        }
        result.sort {
            if $0.id != $1.id { return $0.id < $1.id }
            if $0.sourceBounds.minY != $1.sourceBounds.minY { return $0.sourceBounds.minY < $1.sourceBounds.minY }
            return $0.sourceBounds.minX < $1.sourceBounds.minX
        }
        return result
    }
}

/// Captures an in-process padded PNG crop directly from the app's own NSWindow contentView.
/// Requires zero Screen Recording or Accessibility permissions.
@MainActor
enum FeedbackSnapshotter {
    static func captureCrop(
        in overlayView: NSView,
        rect: CGRect,
        padding: CGFloat = 28,
        highlightRect: Bool = true,
        to destinationURL: URL
    ) -> Bool {
        guard let window = overlayView.window, let contentView = window.contentView else { return false }
        let targetInContent = overlayView.convert(rect, to: contentView)
        let expanded = targetInContent.insetBy(dx: -padding, dy: -padding)
        let cropRect = expanded.intersection(contentView.bounds).integral
        guard cropRect.width >= 2, cropRect.height >= 2 else { return false }

        contentView.layoutSubtreeIfNeeded()
        guard let rep = contentView.bitmapImageRepForCachingDisplay(in: cropRect) else { return false }
        contentView.cacheDisplay(in: cropRect, to: rep)

        if highlightRect {
            let localX = targetInContent.minX - cropRect.minX
            let localY: CGFloat
            if contentView.isFlipped {
                localY = cropRect.maxY - targetInContent.maxY
            } else {
                localY = targetInContent.minY - cropRect.minY
            }
            let highlight = CGRect(
                x: localX,
                y: localY,
                width: targetInContent.width,
                height: targetInContent.height
            ).insetBy(dx: 1, dy: 1)

            if highlight.width > 1, highlight.height > 1, let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = ctx
                ctx.shouldAntialias = true
                NSColor.systemOrange.withAlphaComponent(0.95).setStroke()
                let path = NSBezierPath(roundedRect: highlight, xRadius: 4, yRadius: 4)
                path.lineWidth = 2
                path.stroke()
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        do {
            try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: destinationURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

@MainActor
final class FeedbackTargetProbe: NSView {
    var registrationID: UUID
    var target: FeedbackTarget
    init(id: UUID = UUID(), target: FeedbackTarget) { self.registrationID = id; self.target = target; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { FeedbackWindowRegistry.shared.register(self) }
    }
}

struct FeedbackTargetRegistration: NSViewRepresentable {
    let id: UUID
    let target: FeedbackTarget
    func makeNSView(context: Context) -> FeedbackTargetProbe { FeedbackTargetProbe(id: id, target: target) }
    func updateNSView(_ view: FeedbackTargetProbe, context: Context) { view.registrationID = id; view.target = target }
}

@MainActor
final class FeedbackOverlayBridge: ObservableObject {
    weak var view: FeedbackOverlayProbe?
    var targets: [VisibleFeedbackTarget] {
        guard let view else { return [] }
        return FeedbackWindowRegistry.shared.targets(in: view)
    }
}

@MainActor
final class FeedbackOverlayProbe: NSView {
    weak var session: FeedbackSession?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        session?.captureView = self
        FeedbackWindowRegistry.shared.register(self)
    }
}

struct FeedbackOverlayRegistration: NSViewRepresentable {
    let session: FeedbackSession
    let bridge: FeedbackOverlayBridge
    func makeNSView(context: Context) -> FeedbackOverlayProbe {
        let view = FeedbackOverlayProbe()
        view.session = session
        bridge.view = view
        return view
    }
    func updateNSView(_ view: FeedbackOverlayProbe, context: Context) {
        view.session = session
        bridge.view = view
    }
}
#endif
