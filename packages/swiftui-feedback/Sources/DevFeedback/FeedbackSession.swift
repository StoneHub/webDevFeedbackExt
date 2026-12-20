#if DEBUG
import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum FeedbackCaptureScope: String, CaseIterable, Identifiable {
    case session = "Session"
    case screen = "This Screen"
    case all = "All"

    var id: String { rawValue }
}

@MainActor
final class FeedbackSession: NSObject, ObservableObject, NSWindowDelegate {
    @Published var picking = false
    @Published var interacting = false
    @Published var includeScreenshots = true
    @Published var draft: FeedbackRecord?
    @Published var note = ""
    @Published var acceptance = "" // Retained for compatibility with existing records, never newly collected.
    @Published var records: [FeedbackRecord] = []
    @Published var error: String?
    @Published var message: String?
    @Published var showingCaptures = false
    @Published var captureScope: FeedbackCaptureScope = .session
    private let appID: String
    @Published private(set) var screen: String
    private var history: FeedbackHistory?
    private var panel: NSPanel?
    private var runIDs: [UUID] = []
    weak var captureView: NSView? {
        didSet {
            // A probe may temporarily detach while moving between hosting roots/windows.
            // Keep the old close observer until a new owning window is available.
            if let owner = captureView?.window { observeOwner(owner) }
        }
    }
    private weak var observedOwner: NSWindow?
    private var ownerCloseObserver: NSObjectProtocol?
    private let presentPanel: @MainActor (NSPanel) -> Void
    private let activateWindow: @MainActor (NSWindow) -> Void
    private let writeClipboard: (String) -> Bool
    private let snapshotCrop: @MainActor (NSView, CGRect, URL) -> Bool

    init(
        appID: String,
        screen: String,
        historyURL: URL? = nil,
        presentPanel: @escaping @MainActor (NSPanel) -> Void = { $0.makeKeyAndOrderFront(nil) },
        activateWindow: @escaping @MainActor (NSWindow) -> Void = { $0.makeKeyAndOrderFront(nil) },
        writeClipboard: @escaping (String) -> Bool = { text in
            NSPasteboard.general.clearContents()
            return NSPasteboard.general.setString(text, forType: .string)
        },
        snapshotCrop: @escaping @MainActor (NSView, CGRect, URL) -> Bool = { view, rect, url in
            FeedbackSnapshotter.captureCrop(in: view, rect: rect, to: url)
        }
    ) {
        self.appID = appID; self.screen = screen
        self.presentPanel = presentPanel; self.activateWindow = activateWindow
        self.writeClipboard = writeClipboard; self.snapshotCrop = snapshotCrop
        super.init()
        do {
            let url: URL
            if let historyURL { url = historyURL }
            else {
                let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                let key = Data(appID.utf8).map { String(format: "%02x", $0) }.joined()
                url = root.appendingPathComponent("DevFeedback", isDirectory: true)
                    .appendingPathComponent(key, isDirectory: true).appendingPathComponent("history.json")
            }
            history = try FeedbackHistory(url: url)
            records = history?.records ?? []
        } catch { self.error = "Could not load captures: \(error.localizedDescription)" }
    }

    deinit {
        if let ownerCloseObserver { NotificationCenter.default.removeObserver(ownerCloseObserver) }
    }

    func updateScreen(_ screen: String) {
        guard self.screen != screen else { return }
        // Title and published list/export context change in one main-actor transaction.
        if showingCaptures { panel?.title = "Captures · \(screen)" }
        self.screen = screen
    }

    private func observeOwner(_ owner: NSWindow) {
        guard observedOwner !== owner else { return }
        if let ownerCloseObserver { NotificationCenter.default.removeObserver(ownerCloseObserver) }
        observedOwner = owner
        ownerCloseObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                                     object: owner, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.tearDownOwner() }
        }
    }

    private func tearDownOwner() {
        if let ownerCloseObserver { NotificationCenter.default.removeObserver(ownerCloseObserver) }
        ownerCloseObserver = nil; observedOwner = nil
        picking = false; interacting = false; showingCaptures = false; discard()
        let closingPanel = panel
        panel = nil
        // Removing the hosting view breaks panel → ObservedObject(session). Disable the
        // delegate first so closing an owner cannot trigger discard-and-resume behavior.
        closingPanel?.delegate = nil
        closingPanel?.contentView = nil
        closingPanel?.close()
        captureView = nil
    }

    var screenRecords: [FeedbackRecord] { records.filter { $0.screen == screen } }
    var runRecords: [FeedbackRecord] { runIDs.compactMap { id in records.first { $0.id == id } } }
    var activeScreenRunRecords: [(index: Int, record: FeedbackRecord)] {
        runRecords.enumerated().compactMap { idx, rec in
            rec.screen == screen ? (idx + 1, rec) : nil
        }
    }
    var scopedRecords: [FeedbackRecord] {
        switch captureScope {
        case .session: return runRecords
        case .screen: return screenRecords
        case .all: return records
        }
    }
    var hasUnsavedChanges: Bool { draft != nil && (!note.isEmpty || !acceptance.isEmpty) }
    var canSave: Bool { history != nil && draft != nil }
    func owns(_ window: NSWindow) -> Bool { panel === window || captureView?.window === window }

    func showPanel() {
        showingCaptures = false
        configurePanel(captures: false)
        if let panel { presentPanel(panel) }
    }

    func showCaptures() {
        if hasUnsavedChanges { message = "Save or close this capture before opening the capture list."; showPanel(); return }
        picking = false; interacting = false; discard()
        do { try history?.reload(); records = history?.records ?? [] }
        catch { self.error = "Could not load captures: \(error.localizedDescription)" }
        if runRecords.isEmpty && captureScope == .session {
            captureScope = .screen
        }
        showingCaptures = true
        configurePanel(captures: true)
        if let panel { presentPanel(panel) }
    }

    private func configurePanel(captures: Bool) {
        if panel == nil {
            let window = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 420, height: 280),
                                 styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.hidesOnDeactivate = false; window.delegate = self
            window.contentView = NSHostingView(rootView: FeedbackPanel(session: self))
            panel = window
        }
        guard let panel else { return }
        panel.title = captures ? "Captures · \(screen)" : "Capture feedback"
        let hasPreview = !captures && (draft?.screenshotPath != nil)
        panel.setContentSize(NSSize(width: captures ? 520 : 420, height: captures ? 520 : (hasPreview ? 360 : 250)))
        if !captures, let draft, let view = captureView, let owner = view.window {
            let bounds = CGRect(x: draft.bounds.x, y: draft.bounds.y, width: draft.bounds.width, height: draft.bounds.height)
            let target = owner.convertToScreen(view.convert(bounds, to: nil))
            let available = owner.screen?.visibleFrame ?? target
            let x = min(max(target.minX, available.minX), max(available.minX, available.maxX - panel.frame.width))
            let y = min(max(target.minY - panel.frame.height - 8, available.minY), max(available.minY, available.maxY - panel.frame.height))
            panel.setFrameOrigin(CGPoint(x: x, y: y))
        }
    }

    func startPicking(newRun: Bool = true) {
        guard !hasUnsavedChanges else { message = "Save or close this capture to pick another target."; showPanel(); return }
        discard()
        if newRun { runIDs = []; message = nil }
        showingCaptures = false; interacting = false; picking = true; panel?.orderOut(nil)
        if let owner = captureView?.window { activateWindow(owner) }
    }

    func toggleInteracting() {
        guard picking else { return }
        interacting.toggle()
        if !interacting, let owner = captureView?.window { activateWindow(owner) }
    }

    func discardAndContinue() { discard(); startPicking(newRun: false) }
    func stopPicking() { picking = false; interacting = false; discard(); panel?.orderOut(nil) }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if !showingCaptures { discardAndContinue() }
        return true
    }

    func capture(_ target: FeedbackTarget, bounds: CGRect, appearance: String) {
        beginDraft(target: target, bounds: bounds, appearance: appearance, captureKind: "target")
    }

    func captureRegion(_ rect: CGRect, enclosing: FeedbackTarget?, appearance: String) {
        let target: FeedbackTarget
        if let enclosing {
            target = FeedbackTarget(
                id: "\(enclosing.id).region",
                label: "Region in \(enclosing.label)",
                file: enclosing.file,
                line: enclosing.line
            )
        } else {
            target = FeedbackTarget(
                id: "region.\(screen)",
                label: "Selected region",
                file: "Screen/\(screen)",
                line: 0
            )
        }
        beginDraft(target: target, bounds: rect, appearance: appearance, captureKind: "region")
    }

    private func beginDraft(target: FeedbackTarget, bounds: CGRect, appearance: String, captureKind: String) {
        guard !hasUnsavedChanges else { return }
        discard()
        let recordID = UUID()
        var windowBounds: FeedbackBounds?
        if let view = captureView, let window = view.window {
            let contentSize = window.contentView?.bounds.size ?? window.frame.size
            windowBounds = FeedbackBounds(x: 0, y: 0, width: contentSize.width, height: contentSize.height)
        }

        // Hide the picking overlay first so in-process crop capture sees clean app pixels without overlay chrome.
        picking = false
        interacting = false
        draft = FeedbackRecord(
            id: recordID,
            createdAt: Date(),
            appID: appID,
            screen: screen,
            target: target,
            bounds: FeedbackBounds(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height),
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development",
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development",
            appearance: appearance,
            note: "",
            acceptance: "",
            windowBounds: windowBounds,
            captureKind: captureKind,
            screenshotPath: nil
        )
        note = ""; acceptance = ""; message = nil
        showPanel()

        if includeScreenshots,
           let view = captureView,
           view.window != nil,
           let cropsDir = history?.cropsDirectory,
           bounds.width >= 2,
           bounds.height >= 2 {
            let cropURL = cropsDir.appendingPathComponent("\(recordID.uuidString).png")
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self,
                      let view,
                      view.window != nil,
                      self.draft?.id == recordID,
                      !self.picking
                else { return }
                if self.snapshotCrop(view, bounds, cropURL) {
                    self.draft?.screenshotPath = cropURL.path
                    self.configurePanel(captures: false)
                }
            }
        }
    }

    func discard() {
        // Remove any temporary crop created for an unsaved draft.
        if let unsavedPath = draft?.screenshotPath,
           let draftID = draft?.id,
           !records.contains(where: { $0.id == draftID }),
           let cropsDir = history?.cropsDirectory {
            let fileURL = URL(fileURLWithPath: unsavedPath).standardizedFileURL
            if fileURL.path.hasPrefix(cropsDir.standardizedFileURL.path + "/") {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
        draft = nil; note = ""; acceptance = ""
    }

    func saveAndContinue() {
        guard var record = draft, let history else { return }
        record.note = note; record.acceptance = acceptance
        do {
            try history.save(record)
            records = history.records
            if !runIDs.contains(record.id) { runIDs.append(record.id) }
            // Nil out draft BEFORE discard() so its saved crop PNG is preserved.
            draft = nil; note = ""; acceptance = ""; error = nil
            let copied = writeClipboard(FeedbackHistory.markdown(runRecords))
            if copied { message = "Copied \(runRecords.count) capture\(runRecords.count == 1 ? "" : "s"). Keep picking · Esc to stop." }
            else { error = "Saved locally, but clipboard copy failed. Use Developer → Captures → Copy." }
            startPicking(newRun: false)
        } catch { self.error = error.localizedDescription }
    }

    func delete(_ record: FeedbackRecord) {
        do { try history?.delete(ids: [record.id]); records = history?.records ?? []; runIDs.removeAll { $0 == record.id }; error = nil }
        catch { self.error = error.localizedDescription }
    }

    func copySession() {
        guard !runRecords.isEmpty else { return }
        if writeClipboard(FeedbackHistory.markdown(runRecords)) {
            message = "Copied session (\(runRecords.count) capture\(runRecords.count == 1 ? "" : "s"))."
        } else {
            error = "Could not write to the clipboard."
        }
    }

    func copyScoped() {
        let items = scopedRecords
        guard !items.isEmpty else { return }
        if writeClipboard(FeedbackHistory.markdown(items)) {
            message = "Copied \(items.count) capture\(items.count == 1 ? "" : "s") (\(captureScope.rawValue))."
        } else {
            error = "Could not write to the clipboard."
        }
    }

    func export(markdown: Bool) {
        let items = scopedRecords
        guard !items.isEmpty else { return }
        do {
            let data = markdown ? Data(FeedbackHistory.markdown(items).utf8) : try FeedbackHistory.json(items)
            let save = NSSavePanel()
            save.allowedContentTypes = markdown ? [UTType(filenameExtension: "md") ?? .plainText] : [.json]
            save.nameFieldStringValue = markdown ? "swiftui-feedback.md" : "swiftui-feedback.json"
            guard let panel else { return }
            save.beginSheetModal(for: panel) { [weak self] response in
                guard response == .OK, let url = save.url else { return }
                do { try data.write(to: url, options: .atomic); self?.message = "Exported \(items.count) captures." }
                catch { self?.error = error.localizedDescription }
            }
        } catch { self.error = error.localizedDescription }
    }

    func exportBundle() {
        let items = scopedRecords
        guard !items.isEmpty, let panel else { return }
        let save = NSSavePanel()
        save.canCreateDirectories = true
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        save.nameFieldStringValue = "feedback-bundle-\(stamp)"
        save.beginSheetModal(for: panel) { [weak self] response in
            guard response == .OK, let url = save.url else { return }
            do {
                let folder = try FeedbackHistory.exportBundle(items, to: url)
                _ = self?.writeClipboard(folder.appendingPathComponent("feedback.md").path)
                self?.message = "Exported bundle & copied feedback.md path."
            } catch {
                self?.error = error.localizedDescription
            }
        }
    }
}

private struct FeedbackPanel: View {
    @ObservedObject var session: FeedbackSession
    @FocusState private var noteFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if session.showingCaptures {
                HStack {
                    Text("Captures (\(session.scopedRecords.count))").font(.headline)
                    Spacer()
                    Picker("Scope", selection: $session.captureScope) {
                        ForEach(FeedbackCaptureScope.allCases) { scope in
                            Text(scopeLabel(scope)).tag(scope)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 230)
                    Button("Pick") { session.startPicking(newRun: false) }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if session.scopedRecords.isEmpty {
                            Text("No captures in this scope.").foregroundStyle(.secondary)
                        }
                        ForEach(session.scopedRecords) { record in
                            HStack(alignment: .top, spacing: 10) {
                                if let path = record.screenshotPath, let image = NSImage(contentsOfFile: path) {
                                    Image(nsImage: image)
                                        .resizable()
                                        .aspectRatio(contentMode: .fit)
                                        .frame(width: 72, height: 54)
                                        .clipShape(RoundedRectangle(cornerRadius: 5))
                                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.separator, lineWidth: 0.5))
                                }
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(record.target.label).font(.subheadline.bold())
                                        Text(record.screen)
                                            .font(.caption2.monospaced())
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(.quaternary, in: Capsule())
                                    }
                                    Text(record.target.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                                    if !record.note.isEmpty { Text(record.note).textSelection(.enabled) }
                                    if !record.acceptance.isEmpty {
                                        Text("Legacy acceptance: " + record.acceptance).font(.caption).textSelection(.enabled)
                                    }
                                }
                                Spacer()
                                Button("Delete") { session.delete(record) }.font(.caption)
                            }
                            Divider()
                        }
                    }
                }
                HStack(spacing: 8) {
                    Button("Copy") { session.copyScoped() }
                    Button("Export Bundle…") { session.exportBundle() }
                    Spacer()
                    Button("Markdown…") { session.export(markdown: true) }
                    Button("JSON…") { session.export(markdown: false) }
                }.disabled(session.scopedRecords.isEmpty)
            } else if let draft = session.draft {
                HStack {
                    Text(draft.target.label).font(.headline).lineLimit(1)
                    Spacer()
                    if draft.captureKind == "region" {
                        Text("Region")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.blue.opacity(0.18), in: Capsule())
                    }
                    Button { session.discardAndContinue() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).help("Discard capture and keep picking")
                        .accessibilityLabel("Discard capture and keep picking")
                }
                HStack(spacing: 6) {
                    Text(draft.target.id).font(.caption.monospaced()).textSelection(.enabled).lineLimit(1)
                    Spacer()
                    if let win = draft.windowBounds {
                        Text("\(Int(win.width.rounded()))×\(Int(win.height.rounded()))")
                            .font(.caption2.monospaced()).foregroundStyle(.secondary)
                    }
                }
                if let path = draft.screenshotPath, let image = NSImage(contentsOfFile: path) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: 112)
                        .background(Color.black.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator, lineWidth: 0.5))
                }
                TextField("Note (optional)", text: $session.note, axis: .vertical)
                    .lineLimit(3...5).textFieldStyle(.roundedBorder).focused($noteFocused)
                    .accessibilityIdentifier("dev-feedback.note")
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) { return .ignored }
                        session.saveAndContinue(); return .handled
                    }
                HStack {
                    Button("Stop") { session.stopPicking() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Save") { session.saveAndContinue() }.disabled(!session.canSave)
                        .keyboardShortcut(.return, modifiers: [.command])
                        .accessibilityIdentifier("dev-feedback.save")
                }
            }
            if let error = session.error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            if let message = session.message { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(16)
        .onAppear { noteFocused = true }
        .onChange(of: session.draft?.id) { _, _ in noteFocused = true }
    }

    private func scopeLabel(_ scope: FeedbackCaptureScope) -> String {
        switch scope {
        case .session: return "Session (\(session.runRecords.count))"
        case .screen: return "Screen (\(session.screenRecords.count))"
        case .all: return "All (\(session.records.count))"
        }
    }
}
#endif
