import SwiftUI
#if DEBUG
import AppKit

struct TargetAnchor: Identifiable {
    let id: UUID
    let target: FeedbackTarget
    let anchor: Anchor<CGRect>
    var viewports: [Anchor<CGRect>] = []
}
struct TargetPreference: PreferenceKey {
    static var defaultValue: [TargetAnchor] = []
    static func reduce(value: inout [TargetAnchor], nextValue: () -> [TargetAnchor]) {
        value.append(contentsOf: nextValue())
    }
}

struct VisibleFeedbackTarget: Identifiable {
    let id: UUID
    let target: FeedbackTarget
    let sourceBounds: CGRect
    let visibleBounds: CGRect

    init?(id: UUID, target: FeedbackTarget, bounds: CGRect, viewports: [CGRect]) {
        let visible = viewports.reduce(bounds) { $0.intersection($1) }
        guard !visible.isNull, !visible.isInfinite, visible.width > 0, visible.height > 0 else { return nil }
        self.id = id
        self.target = target
        self.sourceBounds = bounds
        self.visibleBounds = visible
    }

    /// Returns every target whose visible area contains `point`, sorted from smallest area to largest container.
    static func hitStack(at point: CGPoint, from targets: [Self]) -> [Self] {
        targets
            .filter { $0.visibleBounds.contains(point) }
            .sorted { lhs, rhs in
                let lhsArea = lhs.sourceBounds.width * lhs.sourceBounds.height
                let rhsArea = rhs.sourceBounds.width * rhs.sourceBounds.height
                if lhsArea != rhsArea { return lhsArea < rhsArea }
                return lhs.target.id < rhs.target.id
            }
    }

    static func wrappedDepth(_ current: Int, delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let mod = (current + delta) % count
        return mod >= 0 ? mod : mod + count
    }

    static func pick(at point: CGPoint, from targets: [Self], depth: Int = 0) -> Self? {
        let stack = hitStack(at: point, from: targets)
        guard !stack.isEmpty else { return nil }
        let wrapped = wrappedDepth(depth, delta: 0, count: stack.count)
        return stack[wrapped]
    }

    /// Resolves the smallest enclosing target for a dragged marquee region so region notes inherit nearest source file:line.
    static func enclosing(for rect: CGRect, from targets: [Self]) -> Self? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let containing = targets.filter { $0.visibleBounds.contains(center) }
        if let smallest = containing.min(by: {
            ($0.sourceBounds.width * $0.sourceBounds.height) < ($1.sourceBounds.width * $1.sourceBounds.height)
        }) {
            return smallest
        }
        return targets
            .filter { $0.visibleBounds.intersects(rect) }
            .max { lhs, rhs in
                let lhsInt = lhs.visibleBounds.intersection(rect)
                let rhsInt = rhs.visibleBounds.intersection(rect)
                return (lhsInt.width * lhsInt.height) < (rhsInt.width * rhsInt.height)
            }
    }
}

private struct FeedbackTargetModifier: ViewModifier {
    let target: FeedbackTarget
    // SwiftUI retains this identity while the tagged view remains in the hierarchy.
    // A fresh UUID in feedbackTarget() can desynchronize preference and native updates.
    @State private var registrationID = UUID()

    func body(content: Content) -> some View {
        content.background(FeedbackTargetRegistration(id: registrationID, target: target))
            .transformAnchorPreference(key: TargetPreference.self, value: .bounds) { targets, anchor in
                targets.append(TargetAnchor(id: registrationID, target: target, anchor: anchor))
            }
    }
}

@MainActor
final class FeedbackKeyMonitor: ObservableObject {
    private var monitor: Any?

    enum Action: Equatable {
        case cycleStack(reverse: Bool)
        case toggleInteracting
        case stopPicking
    }

    /// Pure event routing decision so key filtering (window scoping, repeats, Interact pass-through) is unit-tested.
    static func route(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        isRepeat: Bool,
        sameWindow: Bool,
        isActive: Bool,
        isInteracting: Bool,
        firstResponderIsText: Bool,
        firstResponderIsControl: Bool
    ) -> Action? {
        guard isActive, sameWindow, !isRepeat else { return nil }
        switch keyCode {
        case 48: // Tab — only cycle container stack while actively picking
            guard !isInteracting else { return nil }
            return .cycleStack(reverse: modifiers.contains(.shift))
        case 49: // Space — in Interact mode, pass through to text fields and focused controls
            if isInteracting && (firstResponderIsText || firstResponderIsControl) {
                return nil
            }
            return .toggleInteracting
        case 53: // Escape — pass through if editing text in Interact mode
            if isInteracting && firstResponderIsText {
                return nil
            }
            return .stopPicking
        default:
            return nil
        }
    }

    func install(
        ownerWindow: @escaping @MainActor () -> NSWindow?,
        isActive: @escaping @MainActor () -> Bool,
        isInteracting: @escaping @MainActor () -> Bool,
        onAction: @escaping @MainActor (Action) -> Void
    ) {
        remove()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let action: Action? = MainActor.assumeIsolated {
                guard let owner = ownerWindow() else { return nil }
                let responder = event.window?.firstResponder
                return Self.route(
                    keyCode: event.keyCode,
                    modifiers: event.modifierFlags,
                    isRepeat: event.isARepeat,
                    sameWindow: event.window === owner,
                    isActive: isActive(),
                    isInteracting: isInteracting(),
                    firstResponderIsText: responder is NSText,
                    firstResponderIsControl: responder is NSControl
                )
            }
            guard let action else { return event }
            MainActor.assumeIsolated { onAction(action) }
            return nil
        }
    }

    func remove() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}

@MainActor
private struct FeedbackOverlay: ViewModifier {
    @StateObject private var session: FeedbackSession
    @StateObject private var bridge = FeedbackOverlayBridge()
    @StateObject private var keyMonitor = FeedbackKeyMonitor()
    private let screen: String
    @Environment(\.colorScheme) private var appearance

    @State private var hoverLocation: CGPoint?
    @State private var hoveredInnermostID: UUID?
    @State private var hoverStackCount = 0
    @State private var stackDepth = 0
    @State private var dragOrigin: CGPoint?
    @State private var dragCurrent: CGPoint?
    @State private var showAllOutlines = false

    init(appID: String, screen: String) {
        self.screen = screen
        _session = StateObject(wrappedValue: FeedbackSession(appID: appID, screen: screen))
    }

    private var activeMarqueeRect: CGRect? {
        guard let origin = dragOrigin, let current = dragCurrent else { return nil }
        let dx = abs(current.x - origin.x)
        let dy = abs(current.y - origin.y)
        guard max(dx, dy) >= 10 else { return nil }
        return CGRect(
            x: min(origin.x, current.x),
            y: min(origin.y, current.y),
            width: dx,
            height: dy
        )
    }

    func body(content: Content) -> some View {
        let capturingSurface = session.picking && !session.interacting
        content.accessibilityHidden(capturingSurface)
        .overlayPreferenceValue(TargetPreference.self) { targets in
            GeometryReader { geometry in
                let anchored = targets.compactMap { target in
                    VisibleFeedbackTarget(
                        id: target.id,
                        target: target.target,
                        bounds: geometry[target.anchor],
                        viewports: target.viewports.map { geometry[$0] } + [CGRect(origin: .zero, size: geometry.size)]
                    )
                }
                let localIDs = Set(targets.map(\.id))
                let resolved = anchored + bridge.targets.filter { !localIDs.contains($0.id) }
                let duplicateIDs = Dictionary(grouping: resolved, by: { $0.target.id }).filter { $0.value.count > 1 }.keys.sorted()
                let hoverStack = hoverLocation.map { VisibleFeedbackTarget.hitStack(at: $0, from: resolved) } ?? []
                let wrappedDepth = VisibleFeedbackTarget.wrappedDepth(stackDepth, delta: 0, count: hoverStack.count)
                let hoveredTarget = hoverStack.isEmpty ? nil : hoverStack[wrappedDepth]

                ZStack(alignment: .topTrailing) {
                    if capturingSurface {
                        // Single capture surface: hover inspects, click picks target, drag captures marquee box.
                        Color.black.opacity(0.05)
                            .contentShape(Rectangle())
                            .onContinuousHover { phase in
                                switch phase {
                                case .active(let point):
                                    hoverLocation = point
                                    let nextStack = VisibleFeedbackTarget.hitStack(at: point, from: resolved)
                                    hoverStackCount = nextStack.count
                                    let nextInnermost = nextStack.first?.id
                                    if nextInnermost != hoveredInnermostID {
                                        hoveredInnermostID = nextInnermost
                                        stackDepth = 0
                                    }
                                case .ended:
                                    hoverLocation = nil
                                    hoveredInnermostID = nil
                                    hoverStackCount = 0
                                    stackDepth = 0
                                }
                            }
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        dragOrigin = value.startLocation
                                        dragCurrent = value.location
                                        hoverLocation = value.location
                                    }
                                    .onEnded { value in
                                        let current = anchored + bridge.targets.filter { !localIDs.contains($0.id) }
                                        let appearanceString = appearance == .dark ? "dark" : "light"
                                        let dx = abs(value.location.x - value.startLocation.x)
                                        let dy = abs(value.location.y - value.startLocation.y)
                                        dragOrigin = nil
                                        dragCurrent = nil

                                        if max(dx, dy) >= 10 {
                                            let rect = CGRect(
                                                x: min(value.startLocation.x, value.location.x),
                                                y: min(value.startLocation.y, value.location.y),
                                                width: dx,
                                                height: dy
                                            )
                                            let enclosing = VisibleFeedbackTarget.enclosing(for: rect, from: current)?.target
                                            session.captureRegion(rect, enclosing: enclosing, appearance: appearanceString)
                                        } else if let hit = VisibleFeedbackTarget.pick(at: value.location, from: current, depth: stackDepth) {
                                            session.capture(hit.target, bounds: hit.sourceBounds, appearance: appearanceString)
                                        }
                                        stackDepth = 0
                                    }
                            )

                        if showAllOutlines {
                            ForEach(resolved) { target in
                                let rect = target.visibleBounds
                                Rectangle()
                                    .strokeBorder(.orange.opacity(0.45), lineWidth: 1)
                                    .frame(width: rect.width, height: rect.height)
                                    .position(x: rect.midX, y: rect.midY)
                                    .allowsHitTesting(false)
                            }
                        }

                        // Accessibility elements remain available for VoiceOver/UI automation without visual clutter.
                        ForEach(resolved) { target in
                            let rect = target.visibleBounds
                            Color.clear
                                .frame(width: rect.width, height: rect.height)
                                .position(x: rect.midX, y: rect.midY)
                                .allowsHitTesting(false)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("Capture feedback: " + target.target.label)
                                .accessibilityIdentifier("dev-feedback.target." + target.target.id)
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction {
                                    session.capture(
                                        target.target,
                                        bounds: target.sourceBounds,
                                        appearance: appearance == .dark ? "dark" : "light"
                                    )
                                }
                        }

                        if let marquee = activeMarqueeRect {
                            Rectangle()
                                .fill(Color.accentColor.opacity(0.14))
                                .overlay(
                                    Rectangle()
                                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                                )
                                .frame(width: marquee.width, height: marquee.height)
                                .position(x: marquee.midX, y: marquee.midY)
                                .allowsHitTesting(false)

                            Text("\(Int(marquee.width.rounded())) × \(Int(marquee.height.rounded()))")
                                .font(.caption2.monospaced().weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(.regularMaterial, in: Capsule())
                                .position(
                                    x: min(max(marquee.midX, 44), max(44, geometry.size.width - 44)),
                                    y: max(18, marquee.minY - 14)
                                )
                                .allowsHitTesting(false)
                        } else if let hovered = hoveredTarget {
                            let rect = hovered.visibleBounds
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.orange.opacity(0.08))
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.orange, lineWidth: 2))
                                .frame(width: rect.width, height: rect.height)
                                .position(x: rect.midX, y: rect.midY)
                                .allowsHitTesting(false)

                            hoverCallout(for: hovered, depth: wrappedDepth, stackCount: hoverStack.count, in: geometry.size)
                                .allowsHitTesting(false)
                        }
                    }

                    // Numbered session pins remain visible across Pick and Interact modes.
                    if session.picking {
                        ForEach(session.activeScreenRunRecords, id: \.record.id) { item in
                            let pinPoint = pinOrigin(for: item.record, in: resolved)
                            Text("\(item.index)")
                                .font(.caption2.bold().monospacedDigit())
                                .foregroundStyle(.white)
                                .frame(width: 20, height: 20)
                                .background(Circle().fill(Color.orange))
                                .overlay(Circle().strokeBorder(.white.opacity(0.9), lineWidth: 1.5))
                                .shadow(radius: 2)
                                .position(x: min(max(pinPoint.x, 14), max(14, geometry.size.width - 14)),
                                          y: min(max(pinPoint.y, 14), max(14, geometry.size.height - 14)))
                                .allowsHitTesting(false)
                        }

                        VStack(alignment: .trailing, spacing: 4) {
                            hudBar(duplicateIDs: duplicateIDs)
                            if let error = session.error {
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(.regularMaterial, in: Capsule())
                            } else if let message = session.message {
                                Text(message)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(.regularMaterial, in: Capsule())
                            }
                        }
                        .padding(8)
                    }
                }
            }
        }
        .background(FeedbackOverlayRegistration(session: session, bridge: bridge))
        .focusedSceneValue(\.devFeedbackSession, session)
        .onChange(of: screen) { _, value in session.updateScreen(value) }
        .onChange(of: session.picking) { _, isPicking in
            if isPicking {
                keyMonitor.install(
                    ownerWindow: { bridge.view?.window },
                    isActive: { session.picking && session.draft == nil && !session.showingCaptures },
                    isInteracting: { session.interacting },
                    onAction: { action in
                        switch action {
                        case .cycleStack(let reverse):
                            guard hoverStackCount > 1 else { return }
                            stackDepth = VisibleFeedbackTarget.wrappedDepth(
                                stackDepth,
                                delta: reverse ? -1 : 1,
                                count: hoverStackCount
                            )
                        case .toggleInteracting:
                            session.toggleInteracting()
                        case .stopPicking:
                            session.stopPicking()
                        }
                    }
                )
            } else {
                keyMonitor.remove()
                hoverLocation = nil
                hoveredInnermostID = nil
                hoverStackCount = 0
                stackDepth = 0
                dragOrigin = nil
                dragCurrent = nil
            }
        }
    }

    private func pinOrigin(for record: FeedbackRecord, in resolved: [VisibleFeedbackTarget]) -> CGPoint {
        if let live = resolved.first(where: { $0.target.id == record.target.id }) {
            return CGPoint(x: live.visibleBounds.minX + 10, y: live.visibleBounds.minY + 10)
        }
        return CGPoint(x: record.bounds.x + 10, y: record.bounds.y + 10)
    }

    private func hoverCallout(
        for target: VisibleFeedbackTarget,
        depth: Int,
        stackCount: Int,
        in containerSize: CGSize
    ) -> some View {
        let rect = target.visibleBounds
        let preferAbove = rect.minY > 42
        let yPos = preferAbove ? rect.minY - 18 : min(containerSize.height - 18, rect.maxY + 18)
        let xPos = min(max(rect.midX, 120), max(120, containerSize.width - 120))
        return HStack(spacing: 6) {
            Text(target.target.label).fontWeight(.semibold)
            Text(target.target.id).foregroundStyle(.secondary).font(.caption2.monospaced())
            if stackCount > 1 {
                Text("\(depth + 1)/\(stackCount) · Tab")
                    .font(.caption2.monospaced())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.orange.opacity(0.22), in: Capsule())
            }
        }
        .font(.caption)
        .lineLimit(1)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.orange.opacity(0.75), lineWidth: 1))
        .shadow(radius: 3)
        .position(x: xPos, y: yPos)
    }

    private func hudBar(duplicateIDs: [String]) -> some View {
        HStack(spacing: 8) {
            Button {
                session.toggleInteracting()
            } label: {
                Label(session.interacting ? "Interact" : "Pick",
                      systemImage: session.interacting ? "hand.tap" : "scope")
            }
            .buttonStyle(.borderedProminent)
            .tint(session.interacting ? .blue : .orange)
            .help("Press Space to switch between Pick and Interact")

            Button {
                session.includeScreenshots.toggle()
            } label: {
                Image(systemName: session.includeScreenshots ? "camera.fill" : "camera")
            }
            .buttonStyle(.bordered)
            .help(session.includeScreenshots ? "Crop screenshots ON" : "Crop screenshots OFF")

            Button {
                showAllOutlines.toggle()
            } label: {
                Image(systemName: showAllOutlines ? "square.dashed.inset.filled" : "square.dashed")
            }
            .buttonStyle(.bordered)
            .help(showAllOutlines ? "Hide all target outlines" : "Show all target outlines")

            if !session.runRecords.isEmpty {
                Button("Copy Session (\(session.runRecords.count))") {
                    session.copySession()
                }
                .buttonStyle(.bordered)
            }

            Button("Captures") { session.showCaptures() }
                .buttonStyle(.bordered)

            if !duplicateIDs.isEmpty {
                Text("\(duplicateIDs.count) dup")
                    .foregroundStyle(.red)
                    .help("Duplicate IDs: " + duplicateIDs.joined(separator: ", "))
            }

            Button("Done") { session.stopPicking() }
                .buttonStyle(.bordered)
                .help("Stop picking (Esc)")
        }
        .font(.caption)
        .controlSize(.small)
        .padding(7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator, lineWidth: 0.75))
        .shadow(radius: 4)
    }
}
#endif

public extension View {
    /// Register a meaningful control or section. Use stable IDs and static labels, never user content.
    /// Repeated components should append a non-sensitive instance key. The source is this call site.
    #if DEBUG
    func feedbackTarget(_ id: String, label: String? = nil, file: String = #fileID, line: UInt = #line) -> some View {
        modifier(FeedbackTargetModifier(target: FeedbackTarget(id: id, label: label ?? id, file: file, line: line)))
    }
    #else
    @inlinable
    func feedbackTarget(_ id: @autoclosure () -> String, label: @autoclosure () -> String? = nil,
                        file: String = #fileID, line: UInt = #line) -> Self { self }
    #endif

    /// Attach to each ScrollView or clipped container, outside its scrolling content.
    /// Both outlines and hit-testing respect all enclosing feedback viewports.
    #if DEBUG
    func feedbackViewport() -> some View {
        transformAnchorPreference(key: TargetPreference.self, value: .bounds) { targets, viewport in
            for index in targets.indices { targets[index].viewports.append(viewport) }
        }
    }
    #else
    @inlinable
    func feedbackViewport() -> Self { self }
    #endif

    /// Install once on each window's content, and separately on any sheet needing capture.
    /// Add FeedbackCommands to the scene to activate capture from its Developer menu.
    /// Idle views have no injected controls; Release builds return the original view.
    #if DEBUG
    @MainActor
    func feedbackOverlay(appID: String, screen: String) -> some View {
        modifier(FeedbackOverlay(appID: appID, screen: screen))
    }
    #else
    @MainActor @inlinable
    func feedbackOverlay(appID: @autoclosure () -> String, screen: @autoclosure () -> String) -> Self { self }
    #endif
}
