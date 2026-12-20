import XCTest
@testable import DevFeedback

#if DEBUG
final class FeedbackHistoryTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }
    private var url: URL { directory.appendingPathComponent("history.json") }
    private func record(note: String = "Increase spacing") -> FeedbackRecord {
        FeedbackRecord(id: UUID(), createdAt: Date(), appID: "test", screen: "status",
                       target: FeedbackTarget(id: "status.save", label: "Save", file: "App/Status.swift", line: 42),
                       bounds: FeedbackBounds(x: 1, y: 2, width: 30, height: 40), appVersion: "1", build: "2", appearance: "dark",
                       note: note, acceptance: "Readable at the minimum window size")
    }
    func testRoundTripEditingPreservesCaptureAndSelectedExport() throws {
        let history = try FeedbackHistory(url: url)
        let first = record()
        let other = record(note: "Unselected private note")
        try history.save(first)
        try history.save(other)
        var edit = first
        edit.note = "Use larger spacing"
        try history.save(edit)
        let loaded = try FeedbackHistory(url: url)
        XCTAssertEqual(loaded.records.count, 2)
        XCTAssertEqual(loaded.records.last?.target, first.target)
        XCTAssertEqual(loaded.records.last?.createdAt, first.createdAt)
        XCTAssertEqual(loaded.records.last?.note, edit.note)
        let selected = loaded.selected([first.id])
        let exported = try JSONDecoder().decode(FeedbackBundle.self, from: FeedbackHistory.json(selected))
        XCTAssertEqual(exported.records.map(\.id), [first.id])
        XCTAssertFalse(FeedbackHistory.markdown(selected).contains(other.note))
        XCTAssertTrue(FeedbackHistory.markdown(selected).contains("App/Status.swift:42"))
        try loaded.delete(ids: [other.id])
        XCTAssertEqual(try FeedbackHistory(url: url).records.map(\.id), [first.id])
    }
    func testIndependentWindowsMergeAndFinderDeletionIsRespected() throws {
        let firstWindow = try FeedbackHistory(url: url)
        let secondWindow = try FeedbackHistory(url: url)
        let first = record()
        let second = record(note: "Second window")
        try firstWindow.save(first)
        try secondWindow.save(second)
        XCTAssertEqual(try FeedbackHistory(url: url).records.count, 2)
        try firstWindow.delete(ids: [first.id])
        XCTAssertEqual(try FeedbackHistory(url: url).records.map(\.id), [second.id])
        try FileManager.default.removeItem(at: url)
        let fresh = record(note: "After emptying history in Finder")
        try secondWindow.save(fresh)
        XCTAssertEqual(try FeedbackHistory(url: url).records.map(\.id), [fresh.id])
    }
    func testWriteFailureDoesNotPublishUnsavedRecord() throws {
        let history = try FeedbackHistory(url: url, write: { _, _ in throw CocoaError(.fileWriteNoPermission) })
        XCTAssertThrowsError(try history.save(record()))
        XCTAssertTrue(history.records.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
    func testCorruptOrFutureHistoryIsPreserved() throws {
        let invalid = Data("not json".utf8)
        try invalid.write(to: url)
        XCTAssertThrowsError(try FeedbackHistory(url: url))
        XCTAssertEqual(try Data(contentsOf: url), invalid)
        let future = Data("{\"schemaVersion\":2,\"source\":\"swiftui-dev-feedback\",\"records\":[]}".utf8)
        try future.write(to: url)
        XCTAssertThrowsError(try FeedbackHistory(url: url))
        XCTAssertEqual(try Data(contentsOf: url), future)
    }
    func testAcceptsOptionalNotesAndRejectsOversizeNotes() throws {
        let history = try FeedbackHistory(url: url)
        try history.save(record(note: ""))
        XCTAssertThrowsError(try history.save(record(note: String(repeating: "a", count: 16_001))))
        XCTAssertEqual(history.records.count, 1)
    }

    func testLegacyV1JsonDecodesAndBundleExportCopiesCropsAndDeleteCleansUp() throws {
        // v1 JSON without windowBounds, captureKind, or screenshotPath must still decode cleanly.
        let legacy = """
        {
          "records": [{
            "acceptance": "",
            "appID": "legacy.app",
            "appVersion": "1.0",
            "appearance": "dark",
            "bounds": {"height": 20, "width": 80, "x": 5, "y": 6},
            "build": "10",
            "createdAt": 700000000,
            "id": "11111111-1111-1111-1111-111111111111",
            "note": "Legacy note",
            "screen": "sources",
            "target": {"file": "Sources.swift", "id": "sources.header", "label": "Header", "line": 12}
          }],
          "schemaVersion": 1,
          "source": "swiftui-dev-feedback"
        }
        """
        try Data(legacy.utf8).write(to: url)
        let history = try FeedbackHistory(url: url)
        XCTAssertEqual(history.records.count, 1)
        XCTAssertNil(history.records.first?.screenshotPath)

        // Save a v2 region record with an owned crop PNG, export bundle, then delete and verify crop cleanup.
        try FileManager.default.createDirectory(at: history.cropsDirectory, withIntermediateDirectories: true)
        let cropURL = history.cropsDirectory.appendingPathComponent("test-crop.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: cropURL)
        let v2 = FeedbackRecord(
            id: UUID(),
            createdAt: Date(),
            appID: "test",
            screen: "frames",
            target: FeedbackTarget(id: "frames.card.region", label: "Region in Card", file: "Frames.swift", line: 88),
            bounds: FeedbackBounds(x: 10, y: 20, width: 120, height: 60),
            appVersion: "1.0",
            build: "42",
            appearance: "dark",
            note: "Tighten spacing here",
            acceptance: "",
            windowBounds: FeedbackBounds(x: 0, y: 0, width: 1512, height: 949),
            captureKind: "region",
            screenshotPath: cropURL.path
        )
        try history.save(v2)

        let md = FeedbackHistory.markdown([v2])
        XCTAssertTrue(md.contains("1512×949"))
        XCTAssertTrue(md.contains("Region: (10, 20, 120×60)"))
        XCTAssertTrue(md.contains("Screenshot: \(cropURL.path)"))

        let bundleDir = directory.appendingPathComponent("bundle-out", isDirectory: true)
        let missingCropRecord = FeedbackRecord(
            id: UUID(),
            createdAt: Date(),
            appID: "test",
            screen: "frames",
            target: FeedbackTarget(id: "frames.missing", label: "Missing Crop", file: "Frames.swift", line: 90),
            bounds: FeedbackBounds(x: 0, y: 0, width: 50, height: 20),
            appVersion: "1.0",
            build: "42",
            appearance: "dark",
            note: "Crop deleted externally",
            acceptance: "",
            screenshotPath: "/tmp/does-not-exist-\(UUID().uuidString).png"
        )
        _ = try FeedbackHistory.exportBundle([v2, missingCropRecord], to: bundleDir)
        let bundleMD = try String(contentsOf: bundleDir.appendingPathComponent("feedback.md"))
        let bundleJSON = try JSONDecoder().decode(
            FeedbackBundle.self,
            from: Data(contentsOf: bundleDir.appendingPathComponent("feedback.json"))
        )
        XCTAssertTrue(bundleMD.contains("Screenshot: crops/test-crop.png"))
        XCTAssertFalse(bundleMD.contains(cropURL.path), "Bundle markdown must use relative crop paths")
        XCTAssertEqual(bundleJSON.records.first?.screenshotPath, "crops/test-crop.png")
        XCTAssertNil(bundleJSON.records.last?.screenshotPath, "Missing crop files must be cleared in bundle exports")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundleDir.appendingPathComponent("crops/test-crop.png").path))

        try history.delete(ids: [v2.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: cropURL.path))
    }
}
#endif
