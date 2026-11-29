import CullCore
import XCTest
@testable import OpenCull

final class RetryFaceAnalysisTests: XCTestCase {
    @MainActor func testRetryReplacesCachedFaceDetectionFailureAndPreservesSuccessfulAnalysis() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("OpenCull-Retry-Faces-\(UUID())")
        let shoot = root.appendingPathComponent("Shoot")
        let state = root.appendingPathComponent("State")
        let suite = "OpenCull-Retry-Faces-\(UUID())"
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: root)
        }
        try fm.createDirectory(at: shoot, withIntermediateDirectories: true)
        let retry = shoot.appendingPathComponent("retry.jpg")
        let unreadable = shoot.appendingPathComponent("unreadable.jpg")
        let healthy = shoot.appendingPathComponent("healthy.jpg")
        for file in [retry, unreadable, healthy] { try Data(file.path.utf8).write(to: file) }
        let store = SessionStore(folder: shoot, baseDirectory: state.appendingPathComponent("Sessions"))
        let items = try PhotoScanner.scan(folder: shoot)
        let retryItem = try XCTUnwrap(items.first { $0.fileName == retry.lastPathComponent })
        let unreadableItem = try XCTUnwrap(items.first { $0.fileName == unreadable.lastPathComponent })
        let healthyItem = try XCTUnwrap(items.first { $0.fileName == healthy.lastPathComponent })
        let retryKey = store.analysisKey(for: retryItem)
        let unreadableKey = store.analysisKey(for: unreadableItem)
        let healthyKey = store.analysisKey(for: healthyItem)
        let measured = PhotoAnalysis(pixelWidth: 256, pixelHeight: 256, captureDate: nil, sharpness: 80,
                                     subjectSharpness: 80, meanLuminance: 0.5, highlightClipping: 0,
                                     shadowClipping: 0, faces: [])
        var failed = measured
        failed.analysisWarnings = ["Face analysis unavailable: transient failure"]
        try store.saveAnalysis([retryKey: failed, unreadableKey: failed, healthyKey: measured])

        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let model = LibraryModel(appDataDirectory: state, defaults: defaults, analyze: { url, _ in
            if url == unreadableItem.url { throw CocoaError(.fileReadUnknown) }
            XCTAssertEqual(url, retryItem.url, "Retry should preserve successful cached photos")
            var recovered = measured
            recovered.faces = [FaceInfo(boundingBox: CGRect(x: 0.2, y: 0.3, width: 0.4, height: 0.4))]
            return recovered
        })
        await model.open(shoot)
        XCTAssertFalse(model.isAnalyzing)
        XCTAssertEqual(model.item(withID: retryItem.id)?.analysis?.faceDetectionFailed, true)
        model.retryAnalysis()
        let deadline = Date().addingTimeInterval(8)
        while model.isAnalyzing && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isAnalyzing)
        XCTAssertEqual(model.item(withID: retryItem.id)?.analysis?.faces.count, 1)
        let saved = try store.readAnalysis()
        XCTAssertEqual(saved[retryKey]?.faceDetectionFailed, false)
        XCTAssertEqual(saved[retryKey]?.faces.count, 1)
        XCTAssertNotNil(model.item(withID: unreadableItem.id)?.analysisError)
        XCTAssertNil(saved[unreadableKey], "A failed retry must evict the original partial analysis")
        XCTAssertEqual(saved[healthyKey], measured)
        XCTAssertTrue(model.flushPendingSaves())
    }
}
